#!/bin/bash
# trace_monitor_v2.sh
# Objetivo    : Monitor de terminal estilo oratop, organizado em views (abas 1-5): 1 Sessões (sessões de UM usuário Oracle, liga/desliga trace 10046 com binds e waits, SQLs ao vivo lidos do .trc); 2 Traces ativos (DBA_ENABLED_TRACES: lista e desliga trace de client_id e de serviço/módulo/ação); 3 Serviço/Módulo (liga trace para sessões futuras por serviço/módulo/ação); 4 Client ID (liga trace por CLIENT_IDENTIFIER); 5 Unified Audit (eventos de DML do usuário em UNIFIED_AUDIT_TRAIL e policies MONITOR_DML_*, alternativa ao trace sem arquivo .trc).
# Banco       : Oracle 19c — shell + SQL*Plus
# Parâmetros  : [USUARIO [SEG]] (sem argumentos: abre o menu inicial; com USUARIO entra direto na view 1; SEG de 1 a 3600, padrão 5: intervalo de atualização da lista; a tecla 0 volta ao menu) | feed <ARQUIVO.trc> [N] (offline: imprime os últimos N eventos de SQL do .trc, padrão 30)
# Altera dados: Sim, sempre com confirmação na linha de status; o rodapé marca com ! as teclas que alteram banco ou disco: (a) !t liga / !d desliga trace de sessão (view 1, DBMS_MONITOR.SESSION_TRACE_ENABLE/DISABLE, s/N); (b) !t trace por serviço/módulo/ação (view 3 liga com a palavra CONFIRMA, ou o nome do serviço se houver mais de 20 sessões; recusa serviço SYS$* e o serviço padrão inteiro; !d na view 2 desliga com s/N; DBMS_MONITOR.SERV_MOD_ACT_TRACE_ENABLE/DISABLE); (c) !t trace por client_id (view 4 liga com CONFIRMA, ou o client_id se houver mais de 20 sessões; !d na view 2 desliga com s/N; DBMS_MONITOR.CLIENT_ID_TRACE_ENABLE/DISABLE); (d) policy de Unified Audit MONITOR_DML_<USUARIO> (view 5, modo policies: !c cria com CREATE AUDIT POLICY + AUDIT POLICY ... BY, !X remove com NOAUDIT POLICY + DROP AUDIT POLICY, ambos com a palavra CONFIRMA); (e) arquivos de trace (view 1): v grava <base>_tkprof.txt e <base>_resumo.txt ao lado do .trc (modo 600, com SQL e binds REAIS; pede s/N, e se já existem só os abre, ou regera com s/N se o .trc for mais novo; ao sair lista os que ficaram, com o rm pronto) e !X (maiúsculo) APAGA o .trc e esses dois (só com a sessão encerrada; lista os 3 e pede s/N). Volta: desligar pela view 1 (d), view 2 (d) ou remover a policy pela view 5 (X); os arquivos gerados saem com X; apagar é irreversível, sem lixeira. Trace com binds grava valores reais no .trc (dado sensível) e o de serviço/módulo pode gerar muitos .trc; a policy audita todo DML do usuário, grava SQL e binds reais no AUDSYS (legível por AUDIT_VIEWER), só vale para sessões novas e persiste depois que o monitor sai (limpeza por DBMS_AUDIT_MGMT fora do monitor). Ao sair, o monitor desliga os traces que ligou (exceto policy de audit) e lista o que sobrou.
# Autor/Data  : Lucas Silva, 2026-12-15

# =====================================================================
# 1. CONFIGURAÇÃO E VALIDAÇÃO
# =====================================================================
# Sem "set -u": no bash 4.2 expandir array vazio com set -u é erro e derrubaria a tela.
umask 077
unset LC_ALL   # LC_ALL anularia o LC_COLLATE e o LC_CTYPE abaixo
# sem charmap UTF-8 os acentos e as setas da tela saem errados: usa um locale UTF-8 instalado, se houver
case "$(locale charmap 2>/dev/null)" in
  UTF-8|utf8) ;;
  *) _la=$(locale -a 2>/dev/null)
     for _l in C.utf8 C.UTF-8 en_US.utf8 en_US.UTF-8; do
       if printf '%s\n' "$_la" | grep -qx -- "$_l"; then export LC_CTYPE=$_l; break; fi
     done
     unset _la _l ;;
esac
export LC_COLLATE=C   # intervalos de regex ([A-Z], [a-z]) por código de caractere, não pela localidade

re_user='^[A-Za-z0-9_$#]+$'
re_os='^[-A-Za-z0-9_.@$#\\]{1,30}$'
re_trc='^[A-Za-z0-9_./+-]+\.trc$'
# Validação ANTES de qualquer valor entrar em SQL (inclusive valores lidos de V$SESSION e DBA_ENABLED_TRACES,
# que são dado de cliente): sem aspas, sem "&", sem "|".
# Sem "#" em módulo/ação e sem "#" ou "-" no início do serviço: o DBMS_MONITOR trata '###ALL_MODULES' e
# '###ALL_ACTIONS' como "todos"; um valor de cliente assim não pode passar por módulo/ação comum.
re_svc='^[A-Za-z0-9_.$][A-Za-z0-9_.$#-]{0,63}$'
re_mod='^[A-Za-z0-9 _.$:/@-]{1,48}$'       # módulo e ação
re_cid='^[A-Za-z0-9_.@:-]{1,64}$'
re_inst='^[A-Za-z0-9_$#]{1,30}$'
re_pol='^MONITOR_DML_[A-Z0-9_$#]{1,30}$'   # forma do nome; o monitor só altera MONITOR_DML_<usuário monitorado>
# Ações da policy padrão. MERGE não é ação válida de policy (é auditado como INSERT/UPDATE/DELETE).
# Os blocos de v5_criar/v5_remover conferem as mesmas três ações: mude nos dois lugares.
POL_ACTIONS='INSERT, UPDATE, DELETE'

# Views: nome na aba.
VNAME=("" "Sessões" "Traces ativos" "Serviço/Módulo" "Client ID" "Unified Audit")
NVIEWS=5

uso() {
cat <<'TXT'
Uso: trace_monitor_v2.sh [USUARIO [SEG]]
     trace_monitor_v2.sh feed <ARQUIVO.trc> [N]

  (sem argumentos)  abre o menu inicial: escolha o que acompanhar e, se preciso, o usuário.
  <USUARIO> [SEG]   entra direto na view 1; SEG (1 a 3600, padrão 5) é o intervalo de
                    atualização da lista de sessões. Exige terminal (stdin e stdout).
  feed <.trc> [N]   offline (sem terminal, sem sqlplus): imprime os últimos N (1 a 200, padrão 30)
                    eventos DML extraídos do .trc com o mesmo parser do monitor.

Teclas globais (todas as views e o menu): setas, PgUp/PgDn (ou k/j) movem; 1-5 ou Tab trocam
        de view; 0 volta ao menu; p pausa; r atualiza; +/- intervalo; u troca o usuário (views
        1, 3, 4 e 5); h ajuda; q sai. Tecla com ! no rodapé ALTERA banco ou disco e pede confirmação.
Views: 1 Sessões, 2 Traces ativos, 3 Serviço/Módulo, 4 Client ID, 5 Unified Audit.
Por ação (uma tecla por verbo): t liga trace (view 1 com TRACE=OFF, views 3 e 4); d desliga trace
        (view 1 com TRACE=ON, view 2); f alterna DML/todos (views 1 e 5); o filtro OSUSER (view 1);
        n digita o valor (views 3 e 4); m alterna eventos/policies e c cria policy (view 5);
        v gera (s/N) e abre o resumo do .trc (SQL e binds REAIS) e o tkprof, ao lado do .trc
        (modo 600; se existem, abre; regera (s/N) se o .trc for mais novo);
        b abre o tkprof; a mostra o caminho do .trc (view 1); X (maiúsculo)
        APAGA: na view 1 o .trc e os 2 gerados (só sessão encerrada; lista os 3
        e pede s/N; conectada: a saída lista o rm); na view 5, modo policies,
        remove a policy MONITOR_DML_<USUARIO>. O visualizador é o less: q volta
        ao monitor. Painel da view 1: o nº à esquerda é a ordem de execução;
        o bloco DBMS_OUTPUT.GET_LINE(S) da ferramenta (SQL Developer) é oculto.
Ligar trace (views 3 e 4) e criar a policy (view 5) pedem a palavra CONFIRMA (mais de 20 sessões:
        o nome do serviço ou o client_id); a policy só vale para sessões novas e grava binds
        reais no AUDSYS. Cores: desligue com NO_COLOR=1.

Requer ORACLE_SID e ORACLE_HOME definidos e usuário SO oracle; conecta com "/ as sysdba".
v usa $ORACLE_HOME/bin/tkprof; sem less no PATH o monitor só mostra o caminho do arquivo.
Aviso: trace com binds grava VALORES REAIS no .trc, no _resumo.txt e no _tkprof.txt (dado sensível).
TXT
}

# =====================================================================
# 2. HELPERS (die, amb, run_sql, num)
# =====================================================================
die() { echo "ERRO: $*" >&2; exit 1; }

num() { [[ "$1" =~ ^[0-9]+$ ]] || die "$2 deve conter só dígitos."; }

# amb: valida o ambiente e define SQLP (caminho completo, sem depender do PATH).
amb() {
  [ -n "${ORACLE_SID:-}" ]  || die "ORACLE_SID não definido (esperado: BDMAXIMA)."
  [ -n "${ORACLE_HOME:-}" ] || die "ORACLE_HOME não definido."
  [[ "$ORACLE_HOME" == /* ]] || die "ORACLE_HOME deve ser caminho absoluto."
  [ -x "$ORACLE_HOME/bin/sqlplus" ] || die "$ORACLE_HOME/bin/sqlplus não encontrado ou sem permissão de execução."
  unset SQLPATH TWO_TASK ORACLE_PATH   # sem login.sql/glogin de terceiros pelo caminho de busca
  SQLP="$ORACLE_HOME/bin/sqlplus"
}

# Limites de tempo: só se o comando timeout existir (--foreground mantém o Ctrl+C chegando ao sqlplus).
TMO20=(); TMO5=(); TMO60=()
if command -v timeout >/dev/null 2>&1; then TMO20=(timeout -k 3 --foreground 20); TMO5=(timeout 5); TMO60=(timeout 60); fi

# run_sql "<sql>" [prefixo]: roda no sqlplus (limite de 20 s) e imprime a saída; sai com 2 em ORA-/SP2-.
# Sempre chamada dentro de $( ), então o exit só encerra o subshell e o monitor continua.
# O filtro mantém só ASCII imprimível (mais TAB e LF): dado do banco não injeta escape no terminal.
run_sql() {
  local out rc
  out=$(printf '%s\n' \
    'whenever sqlerror exit failure' \
    'set define off feedback off pagesize 0 linesize 300 trimspool on verify off' \
    'set colsep |' \
    'alter session set nls_sort=binary;' \
    "${2:-}" "$1" 'exit' | "${TMO20[@]}" "$SQLP" -S / as sysdba 2>&1)
  rc=$?
  out=$(printf '%s\n' "$out" | LC_ALL=C tr -cd '\011\012\040-\176')
  if [ $rc -ne 0 ] || printf '%s\n' "$out" | grep -qE '^(ORA|SP2)-[0-9]+:'; then
    printf '%s\n' "$out" >&2
    # 124 = TERM no prazo; 137 = KILL do -k 3 (sqlplus não saiu com o TERM)
    if [ $rc -eq 124 ] || { [ $rc -eq 137 ] && [ "${#TMO20[@]}" -gt 0 ]; }; then echo "ERRO: sqlplus excedeu 20 s (timeout)." >&2
    else echo "ERRO: sqlplus falhou (código $rc)." >&2; fi
    exit 2
  fi
  printf '%s\n' "$out"
}

# san <texto>: só ASCII imprimível (para dado do banco mostrado na tela).
san() { printf '%s' "$1" | LC_ALL=C tr -cd '\040-\176'; }

# =====================================================================
# 3. TERMINAL (cores, tamanho, quadro, prompts, confirmação)
# =====================================================================
rows=24; cols=80; W=79; F=""; RESIZE=0; F_CLEAR=0
C_BLD=""; C_REV=""; C_DIM=""; C_RST=""; C_GRN=""; C_YEL=""; C_RED=""; C_FG=""; S_ERR="1"
K_ON=""; K_OFF=""; B_ON=""; B_OFF=""   # destaque de tecla (verde) e da marca "!" (amarelo); sem cor, negrito

# cores_init: negrito/reverso/esmaecido são atributos e ficam sempre (o reverso marca a seleção);
# verde/amarelo/vermelho só com terminal de 8+ cores e NO_COLOR indefinido.
cores_init() {
  local nc
  C_BLD=$'\033[1m'; C_REV=$'\033[7m'; C_DIM=$'\033[2m'; C_RST=$'\033[0m'; S_ERR="1;7"
  K_ON=$C_BLD; K_OFF=$'\033[22m'; B_ON=$C_BLD; B_OFF=$'\033[22m'
  if [ -z "${NO_COLOR+x}" ] && [ -n "${TERM:-}" ] && [ "$TERM" != dumb ]; then
    nc=$(tput colors 2>/dev/null)
    if [[ "$nc" =~ ^[0-9]+$ ]] && [ "$nc" -ge 8 ]; then
      C_GRN=$'\033[32m'; C_YEL=$'\033[33m'; C_RED=$'\033[31m'; C_FG=$'\033[39m'; S_ERR="1;31"
      # fecham só a cor/intensidade (39/22), nunca o reset total: o reverso da barra continua
      K_ON=$C_GRN; K_OFF=$C_FG; B_ON=$'\033[1;33m'; B_OFF=$'\033[22;39m'
    fi
  fi
}

tamanho() {
  local sz r c
  sz=$(stty size 2>/dev/null)
  read -r r c <<< "$sz"
  [[ "$r" =~ ^[0-9]+$ && "$c" =~ ^[0-9]+$ ]] && [ "$r" -gt 0 ] && [ "$c" -gt 0 ] || { r=24; c=80; }
  rows=$r; cols=$c; W=$((c-1))   # W: uma coluna a menos, para o \033[K não apagar o último caractere
}

OLD_STTY=""
# O que ESTE monitor ligou e ainda não desligou: "SID,SERIAL#" (sessão), "SVC:serviço|módulo|ação"
# (* = qualquer; "|" não passa em nenhuma regex, "/" passa no módulo), "CID:client_id" e "POL:policy".
TRACED=()
# Arquivos _resumo.txt/_tkprof.txt gerados nesta execução (SQL e binds REAIS): a saída lista os que ainda existem.
GERADOS=()

term_entrar() {
  OLD_STTY=$(stty -g 2>/dev/null)
  printf '\033[?1049h\033[?25l\033[2J'
  stty -echo -icanon min 1 time 0 2>/dev/null   # teclas digitadas durante o sqlplus ficam disponíveis
}

# term_restaurar: sai do buffer alternativo e devolve o stty de antes (usada na saída e ao abrir o less).
term_restaurar() {
  printf '\033[?25h\033[?1049l'
  if [ -n "$OLD_STTY" ]; then stty "$OLD_STTY" 2>/dev/null || stty sane 2>/dev/null; else stty sane 2>/dev/null; fi
}

# term_sair (trap EXIT; q, INT, TERM e HUP saem por ele): restaura o terminal, desliga os traces que o monitor
# ligou (não as policies) e avisa do que sobrou. Roda uma vez só (SAINDO), mesmo se o trap disparar de novo.
SAINDO=0
term_sair() {
  [ "$SAINDO" -eq 0 ] || return 0
  SAINDO=1
  if [ "${#TMO20[@]}" -gt 0 ]; then
    trap '' INT TERM HUP   # o desligamento não é interrompido no meio; o TMO20 limita a espera
    term_restaurar
    traced_desligar
  else
    # sem timeout, um sqlplus travado prenderia a saída: não desliga, só avisa
    term_restaurar
    [ "${#TRACED[@]}" -eq 0 ] || printf 'sem timeout: desligue manualmente (view 2, d).\n' >&2
  fi
  traced_aviso
  gerados_aviso
}

# sinais_off / sinais_on: em volta de ligar + registrar em TRACED (Ctrl+C não sai no meio); on = traps do laço.
sinais_off() { [ "${#TMO20[@]}" -eq 0 ] || trap '' INT TERM HUP; }   # sem timeout, Ctrl+C precisa sair

# interrompido <saída> <rc>: 0 se o sqlplus foi interrompido ou estourou o tempo (estado desconhecido):
# timeout, ORA-01013 (cancelado) ou sinal (código >= 128, direto ou no "falhou (código N)" do run_sql).
interrompido() {
  [[ "$1" != *"excedeu 20 s"* && "$1" != *ORA-01013* ]] || return 0
  [ "$2" -lt 128 ] || return 0
  [[ "$1" =~ falhou\ \(código\ ([0-9]+)\) ]] && [ "${BASH_REMATCH[1]}" -ge 128 ]
}
sinais_on() { trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP; }

# traced_desligar (saída): desliga, num único sqlplus (limite TMO20), os traces de sessão, serviço e client_id
# de TRACED. Policy (POL:) fica: é persistente por decisão do operador. Cada alvo tem bloco próprio (a falha
# de um não para os outros) e só o índice volta na saída. Valores revalidados antes de entrar no SQL.
# TRACED fica só com as policies e os que falharam, para o traced_aviso.
traced_desligar() {
  local t i=0 s r sv md ac x mq aq blk="" out rc st em ok
  local -a KEEP=() ENT=() LAB=()
  local -A RES=()
  for t in "${TRACED[@]}"; do
    case "$t" in
      POL:*) KEEP+=("$t"); continue ;;
      CID:*)
        sv=${t#CID:}; LAB[i]="client_id $sv"; ok=0
        if [[ "$sv" =~ $re_cid ]]; then ok=1; blk+="  begin
    select count(*) into n from dba_enabled_traces where trace_type = 'CLIENT_ID' and primary_id = '$sv';
    if n > 0 then dbms_monitor.client_id_trace_disable(client_id=>'$sv'); dbms_output.put_line('R|$i|OK');
    else dbms_output.put_line('R|$i|JA'); end if;
  exception when others then dbms_output.put_line('R|$i|ERR|' || substr(sqlerrm, 1, 200));
  end;
"; fi ;;
      SVC:*)
        LAB[i]="serviço/módulo/ação ${t#SVC:}"; ok=0
        # chave "SVC:serviço|módulo|ação" (* = qualquer): exatamente 3 campos, revalidados
        IFS='|' read -r sv md ac x <<< "${t#SVC:}"
        # os 3 preenchidos (* conta) antes de virar vazio: "SVC:A|x" não é chave do monitor
        if [ -z "$x" ] && [ -n "$sv" ] && [ -n "$md" ] && [ -n "$ac" ]; then
          [ "$md" != '*' ] || md=""; [ "$ac" != '*' ] || ac=""
          if [[ "$sv" =~ $re_svc && "$sv" != '#'* ]] && { [ -z "$md" ] || [[ "$md" =~ $re_mod ]]; } \
             && { [ -z "$ac" ] || [[ "$ac" =~ $re_mod ]]; }; then
            ok=1
            # módulo/ação vazios = qualquer: mesmas constantes do v2_acao_desliga
            mq="dbms_monitor.all_modules"; [ -z "$md" ] || mq="'$md'"
            aq="dbms_monitor.all_actions"; [ -z "$ac" ] || aq="'$ac'"
            blk+="  begin
    select count(*) into n from dba_enabled_traces
     where trace_type like 'SERVICE%' and primary_id = '$sv' and instance_name is null
       and nvl(decode(qualifier_id1, '###ALL_MODULES', null, qualifier_id1), '~') = nvl('$md', '~')
       and nvl(decode(qualifier_id2, '###ALL_ACTIONS', null, qualifier_id2), '~') = nvl('$ac', '~');
    if n > 0 then
      dbms_monitor.serv_mod_act_trace_disable(service_name=>'$sv', module_name=>$mq, action_name=>$aq, instance_name=>NULL);
      dbms_output.put_line('R|$i|OK');
    else dbms_output.put_line('R|$i|JA'); end if;
  exception when others then dbms_output.put_line('R|$i|ERR|' || substr(sqlerrm, 1, 200));
  end;
"
          fi
        fi ;;
      *)
        s=${t%,*}; r=${t#*,}; LAB[i]="SID $s,$r"; ok=0
        # sessão já encerrada não é erro (JA): o trace acabou com ela
        if [[ "$s" =~ ^[0-9]+$ && "$r" =~ ^[0-9]+$ ]]; then ok=1; blk+="  begin
    select count(*) into n from v\$session where sid = $s and serial# = $r and type = 'USER';
    if n = 1 then dbms_monitor.session_trace_disable(session_id=>$s, serial_num=>$r); dbms_output.put_line('R|$i|OK');
    else dbms_output.put_line('R|$i|JA'); end if;
  exception when others then dbms_output.put_line('R|$i|ERR|' || substr(sqlerrm, 1, 200));
  end;
"; fi ;;
    esac
    ENT[i]=$t
    [ "$ok" -eq 1 ] || RES[$i]="ERR|valor não validado; nada enviado ao banco"
    i=$((i+1))
  done
  [ "$i" -gt 0 ] || return 0
  if [ -n "$blk" ]; then
    blk=${blk%$'\n'}   # sem linha em branco antes do end;
    printf 'Desligando os traces ligados pelo monitor (até ~25 s)...\n' >&2
    out=$(run_sql "declare
  n number;
begin
$blk
end;
/" 'set serveroutput on size unlimited' 2>&1); rc=$?
    while IFS='|' read -r t s r em; do
      [ "$t" = R ] && [[ "$s" =~ ^[0-9]+$ ]] && [ -n "${ENT[s]+x}" ] && [ -z "${RES[$s]+x}" ] && RES[$s]="$r|$em"
    done <<< "$out"
    em=$(printf '%s\n' "$out" | grep -E '^(ORA|SP2)-|^ERRO:' | head -1)
    [ $rc -eq 0 ] || em=${em:-sqlplus falhou (código $rc)}
  fi
  for ((t = 0; t < i; t++)); do
    st=${RES[$t]:-ERR|sem resposta do banco: ${em:-?}}
    case "$st" in
      OK\|*) printf 'trace desligado: %s\n' "${LAB[t]}" >&2 ;;
      JA\|*)
        case "${ENT[t]}" in
          SVC:*|CID:*) printf 'trace desligado: %s (já não estava ligado)\n' "${LAB[t]}" >&2 ;;
          *) printf 'trace desligado: %s (sessão já encerrada)\n' "${LAB[t]}" >&2 ;;
        esac ;;
      *) printf 'falhou: %s: %s\n' "${LAB[t]}" "${st#ERR|}" >&2; KEEP+=("${ENT[t]}") ;;
    esac
  done
  TRACED=("${KEEP[@]}")
}

# gerados_add <arquivo>...: registra (sem repetir) arquivo gerado pelo monitor.
gerados_add() {
  local f g
  for f in "$@"; do
    for g in "${GERADOS[@]}"; do [ "$g" != "$f" ] || continue 2; done
    GERADOS+=("$f")
  done
}

# gerados_aviso: na saída, lista os gerados que ainda existem e imprime o rm pronto; o monitor não apaga sozinho.
gerados_aviso() {
  local g ses=0
  local -a ex=()
  for g in "${GERADOS[@]}"; do [ ! -e "$g" ] || ex+=("$g"); done
  [ "${#ex[@]}" -gt 0 ] || return 0
  # entrada de sessão em TRACED é "SID,SERIAL#" (as demais têm prefixo SVC:, CID: ou POL:)
  for g in "${TRACED[@]}"; do case "$g" in SVC:*|CID:*|POL:*) ;; *) ses=1 ;; esac; done
  {
    printf 'Atenção: arquivos gerados pelo monitor (SQL e binds REAIS) ainda existem:\n'
    printf '  %s\n' "${ex[@]}"
    [ "$ses" -eq 0 ] || printf 'Atenção: desligue o trace (view 1, d) antes de apagar o .trc.\n'
    printf 'Para apagar, rode:\n  rm --'
    printf ' %q' "${ex[@]}"
    printf '\n'
  } >&2
}

traced_aviso() {
  local t
  if [ "${#TRACED[@]}" -gt 0 ]; then
    {
      printf 'Atenção: trace/auditoria pode estar ainda LIGADO (trace com binds grava valores reais) em:'
      for t in "${TRACED[@]}"; do
        case "$t" in
          SVC:*) printf ' serviço/módulo/ação %s (use a view 2 para desligar);' "${t#SVC:}" ;;
          CID:*) printf ' client_id %s (use a view 2 para desligar);' "${t#CID:}" ;;
          POL:*) printf ' policy de audit %s (view 5, modo policies, X remove);' "${t#POL:}" ;;
          *) printf ' SID %s SERIAL# %s (view 1, d desliga);' "${t%,*}" "${t#*,}" ;;
        esac
      done
      printf '\nDesligue com o monitor, DBMS_MONITOR (SESSION_TRACE_DISABLE, SERV_MOD_ACT_TRACE_DISABLE, CLIENT_ID_TRACE_DISABLE) ou NOAUDIT POLICY + DROP AUDIT POLICY.\n'
      printf 'Confira DBA_ENABLED_TRACES (view 2) e AUDIT_UNIFIED_ENABLED_POLICIES (view 5).\n'
    } >&2
  fi
}

# traced_add / traced_del <sid> <serial> | <chave>: mantêm TRACED (a chave é "$1" ou "$1,$2").
traced_add() {
  local t k="$1${2+,$2}"
  for t in "${TRACED[@]}"; do [ "$t" != "$k" ] || return 0; done
  TRACED+=("$k")
}
traced_del() {
  local t new=() k="$1${2+,$2}"
  for t in "${TRACED[@]}"; do [ "$t" = "$k" ] || new+=("$t"); done
  TRACED=("${new[@]}")
}

# emit_raw <texto já pronto> [SGR]: acrescenta uma linha ao quadro (o texto pode ter escapes próprios).
emit_raw() {
  if [ -n "${2:-}" ]; then F+=$'\033['"$2"'m'"$1"$'\033[0m\033[K\n'
  else F+="$1"$'\033[K\n'; fi
}

# emit <texto simples> [SGR]: trunca em W; com SGR, preenche a linha toda (barra).
emit() {
  local s=${1:0:W}
  if [ -n "${2:-}" ]; then printf -v s '%-*s' "$W" "$s"; fi
  emit_raw "$s" "${2:-}"
}

# kfmt <fonte>: tecla marcada como {t} ou {!t} (o "!" avisa que a ação ALTERA banco ou disco).
# KC = versão colorida (tecla em verde, "!" em amarelo); KP = versão plana, sem marcadores: só ela mede largura.
kfmt() {
  local s=$1 t k
  KC=""; KP=""
  while [[ "$s" == *'{'* ]]; do
    t=${s%%\{*}; s=${s#*\{}
    k=${s%%\}*}; s=${s#*\}}
    KP+="$t$k"; KC+="$t"
    if [[ "$k" == '!'* ]]; then KC+="${B_ON}!${B_OFF}${K_ON}${k:1}${K_OFF}"; else KC+="${K_ON}${k}${K_OFF}"; fi
  done
  KP+=$s; KC+=$s
}

# emit_k <fonte com {tecla}> [SGR]: como emit, com as teclas coloridas; com SGR preenche a linha (barra).
# Não cabendo em W, tenta "user" no lugar de "usuário"; ainda assim, corta o texto plano (sem cor).
emit_k() {
  local p
  kfmt "$1"
  if [ "${#KP}" -gt "$W" ]; then
    kfmt "${1//usuário/user}"
    if [ "${#KP}" -gt "$W" ]; then emit "$KP" "${2:-}"; return 0; fi
  fi
  if [ -n "${2:-}" ]; then printf -v p '%*s' "$((W-${#KP}))" ''; emit_raw "$KC$p" "$2"
  else emit_raw "$KC"; fi
}

# flush: desenha o quadro sem limpar a tela (cada linha termina em \033[K, e \033[J apaga o resto).
flush() {
  F=${F%$'\n'}
  if [ "$F_CLEAR" -eq 1 ]; then printf '\033[2J'; F_CLEAR=0; fi
  printf '\033[H%s\033[J' "$F"
}

# le_linha <pergunta>: lê uma linha com eco na linha de status; resposta em ANS.
le_linha() {
  ANS=""
  printf '\033[%d;1H\033[K%s\033[?25h' "$((rows-2))" "$1"   # linha de status: rows-2 (o rodapé tem 2 linhas)
  stty echo icanon 2>/dev/null
  IFS= read -r ANS
  stty -echo -icanon min 1 time 0 2>/dev/null
  printf '\033[?25l'
}

# confirma <pergunta>: s/N na própria linha de status; só "s" minúsculo confirma.
# CFL (opcional, já quebrado em até W colunas): linhas mostradas logo acima da pergunta; zerado ao sair.
CFL=()
confirma() {
  local c="" erro_old=$erro i m=${#CFL[@]}
  erro=""                                   # o erro antigo não disputa espaço com a pergunta
  msg="[s/N] $1"; HINT_OFF=1; draw          # [s/N] no início da linha: nunca é truncado
  for ((i = 0; i < m; i++)); do printf '\033[%d;1H\033[K%s' "$((rows-2-m+i))" "${CFL[i]}"; done
  CFL=()
  while IFS= read -rsn1 -t 0.05 c; do :; done
  c=""
  IFS= read -rsn1 c
  HINT_OFF=0; erro=$erro_old
  [ "$c" = s ]
}

# cf_cancel: mensagem após confirma_forte retornar 1 (cancelado pelo usuário ou aviso que não cabe).
CF_MSG=""
cf_cancel() { msg=${CF_MSG:-Cancelado: nada alterado.}; return 0; }

# confirma_forte <palavra> <pergunta> [linha de aviso...]: exige DIGITAR a palavra exata (CONFIRMA, ou o nome
# do alvo quando o alcance é grande); qualquer outra coisa cancela. As linhas de aviso ficam acima da pergunta;
# as que começam com ATENÇÃO saem em destaque. Mesmo descarte do buffer de teclas do confirma.
confirma_forte() {
  local pal=$1 perg=$2 c="" i m s sty erro_old=$erro
  local -a OUT=() STY=()
  shift 2
  # linhas mais largas que o terminal são quebradas (nada é cortado); no máximo rows-6 linhas
  for s in "$@"; do
    case "$s" in ATENÇÃO*) sty=$S_ERR ;; *) sty=1 ;; esac
    while [ "${#s}" -gt "$W" ]; do OUT+=("${s:0:W}"); STY+=("$sty"); s="  ${s:W}"; done
    OUT+=("$s"); STY+=("$sty")
  done
  m=${#OUT[@]}
  CF_MSG=""
  # aviso que não cabe no terminal não é truncado: cancela
  if [ "$m" -gt $((rows-6)) ]; then CF_MSG="Cancelado: aviso não cabe no terminal; aumente a janela. Nada alterado."; return 1; fi
  erro=""; msg=""; HINT_OFF=1; draw
  while IFS= read -rsn1 -t 0.05 c; do :; done
  for ((i = 0; i < m; i++)); do
    printf '\033[%d;1H\033[K\033[%sm%s\033[0m' "$((rows-2-m+i))" "${STY[i]}" "${OUT[i]}"
  done
  le_linha " $perg"
  HINT_OFF=0; erro=$erro_old
  [ "$ANS" = "$pal" ]
}

# le_tecla: define KEY (UP DOWN PGUP PGDN TAB ENTER IGN ou o próprio caractere).
# Retorna 0 com tecla, 1 em tempo esgotado (0,5 s), 2 se o stdin fechou.
le_tecla() {
  local k="" rc s2 x
  KEY=""
  IFS= read -rsn1 -t 0.5 k; rc=$?
  [ $rc -le 128 ] || return 1
  [ $rc -eq 0 ] || return 2
  case "$k" in
    $'\e')
      s2=""
      IFS= read -rsn2 -t 0.15 s2
      case "$s2" in
        '[A'|'OA') KEY=UP ;;
        '[B'|'OB') KEY=DOWN ;;
        '[5') IFS= read -rsn1 -t 0.15 x; KEY=PGUP ;;
        '[6') IFS= read -rsn1 -t 0.15 x; KEY=PGDN ;;
        *) KEY=IGN   # sequência desconhecida (F1-F12, Home...): descarta o resto, sem vazar dígitos
           while IFS= read -rsn1 -t 0.02 x; do :; done ;;
      esac ;;
    $'\t') KEY=TAB ;;
    k) KEY=UP ;;
    j) KEY=DOWN ;;
    "") KEY=ENTER ;;   # read devolve vazio na quebra de linha (Enter)
    *) KEY=$k ;;
  esac
  return 0
}

# =====================================================================
# 4. PARSER DO TRACE (10046): usado pelo painel da view 1 e pelo subcomando feed
# =====================================================================
# trc_nome_ok <arquivo> [ora]: mesmas regras de nome do `ver` (+ *_ora_*.trc quando "ora").
trc_nome_ok() {
  local a=$1
  [[ "$a" =~ $re_trc ]] || return 1
  if [[ "$a" == -* || "$a" == *..* ]]; then return 1; fi
  if [ "${2:-}" = ora ]; then [[ "${a##*/}" == *_ora_*.trc ]] || return 1; fi
  return 0
}

# Estado: T_OFF = bytes já consumidos (-1 = ainda não lido, começa pela cauda),
# T_SQL/T_OCT/T_SID = texto, oct e sql_id por cursor, EVA = todos os eventos (dep=0), EVD = só DML; anéis de 200.
declare -A T_SQL T_OCT T_SID
T_SQL=(); T_OCT=(); T_SID=(); EVA=(); EVD=()
T_OFF=-1; T_SKIP=0; T_KEY=""; CNT_A=0; CNT_D=0
EXSEQ=0; CNT_OCULT=0   # ordem de execução no painel e blocos DBMS_OUTPUT da ferramenta ocultados

# O awk é sem estado entre chamadas: imprime P|cursor|oct|sqlid|0|texto a cada PARSING IN CURSOR dep=0
# (o bash guarda o mapa), X|cursor|e|r|plh|binds a cada EXEC dep=0 (o bash resolve o texto e cria o evento,
# (texto e binds são o último campo: podem conter "|"; sqlid vazio em trace antigo, sem sqlid=)
# assim a reexecução, que não repete o PARSING, aparece de novo) e, por último, OFF|bytes que
# podem ser consumidos com segurança: o menor entre o fim da última linha completa, o início de um
# PARSING sem END OF STMT e o início de um BINDS (dos últimos 32 KB) ainda sem o EXEC do mesmo cursor.
# Os binds são guardados por cursor (B[c]): SQL recursivo (dep>0) entre o BINDS e o EXEC do pai não os
# perde. A saída é bufferizada e só sai o que começa antes do offset seguro, para o próximo lote,
# que recomeça nele, não repetir evento.
AWK_TRC='
function limpa(s) { gsub(/[ \t\r]+/, " ", s); sub(/^ /, "", s); sub(/ $/, "", s); return s }
function campo(re, s,   v) { if (match(s, re)) { v = substr(s, RSTART, RLENGTH); sub(/^[^=]*=/, "", v); return v } return "" }
function put(p, l) { nout++; op[nout] = p; ol[nout] = l }
BEGIN { pos = 0; intxt = 0; inb = 0; nout = 0; bcur = "" }
{
  ln = length($0) + 1
  if (pos + ln > tam) exit
  start = pos; pos += ln
  if (skip1 && NR == 1) next
  if (intxt) {
    if ($0 ~ /^END OF STMT/) { intxt = 0; if (keep) put(blk, "P|" cur "|" oct "|" sqid "|0|" substr(limpa(txt), 1, 1000)) }
    else if (length(txt) < 4000) txt = txt " " $0
    next
  }
  if ($0 ~ /^ /) {
    if (inb && $0 ~ /^ +value=/) { v = $0; sub(/^ +value=/, "", v); if (length(B[bcur]) < 300) B[bcur] = B[bcur] (B[bcur] == "" ? "" : ", ") v }
    next
  }
  inb = 0
  if ($0 ~ /^PARSING IN CURSOR #[0-9]+ /) {
    cur = $4; sub(/^#/, "", cur)
    oct = campo(" oct=[0-9]+", $0); keep = (campo(" dep=[0-9]+", $0) == "0")
    sqid = campo(" sqlid=.[0-9a-z]+.", $0); gsub(/[^0-9a-z]/, "", sqid)
    intxt = 1; txt = ""; blk = start
  } else if ($0 ~ /^BINDS #[0-9]+:/) {
    c = $2; sub(/:.*/, "", c); sub(/^#/, "", c)
    bcur = c; B[c] = ""; Boff[c] = start; inb = 1
  } else if ($0 ~ /^EXEC #[0-9]+:/) {
    c = $2; sub(/:.*/, "", c); sub(/^#/, "", c)
    if (campo(",dep=[0-9]+", $0) == "0") put(start, "X|" c "|" campo(",e=[0-9]+", $0) "|" campo(",r=[0-9]+", $0) "|" campo(",plh=[0-9]+", $0) "|" limpa(B[c]))
    delete B[c]; delete Boff[c]
  }
}
END {
  safe = pos; if (intxt) safe = blk
  for (k in Boff) if (pos - Boff[k] < 32768 && Boff[k] < safe) safe = Boff[k]
  for (i = 1; i <= nout; i++) if (op[i] < safe) print ol[i]
  print "OFF|" safe
}
'

# ev_add <cursor> <e> <r> <plh> <binds>: cria um evento a partir de um EXEC dep=0.
# sql_id + plan hash (plh) acham o child em V$SQL (o 10046 não grava child_number).
ev_add() {
  local cur=$1 e=$2 r=$3 plh=$4 bv=$5 txt oct sqid="" lab el ln
  if [ -n "${T_SQL[$cur]+x}" ]; then txt=${T_SQL[$cur]}; oct=${T_OCT[$cur]}; sqid=${T_SID[$cur]}
  else txt="(cursor #$cur sem texto na janela)"; oct=""; fi
  [[ "$sqid" =~ ^[0-9a-z]{13}$ ]] || sqid="-"
  [[ "$plh" =~ ^[0-9]+$ ]] || plh="-"
  case "$oct" in
    2) lab=INSERT ;; 3) lab=SELECT ;; 6) lab=UPDATE ;; 7) lab=DELETE ;;
    47) lab="PL/SQL" ;; 170) lab=CALL ;; 189) lab=MERGE ;; "") lab="?" ;; *) lab="oct$oct" ;;
  esac
  [[ "$e" =~ ^[0-9]+$ ]] || e=0
  e=$((10#$e))
  if [ "$e" -ge 1000 ]; then el="$((e/1000))ms"; else el="${e}us"; fi
  [ -z "$bv" ] || bv=" [$bv]"
  # bloco que a ferramenta (SQL Developer etc.) roda após cada comando para ler o DBMS_OUTPUT: só conta
  if [ "$oct" = 47 ] && [[ "${txt,,}" == *dbms_output.get_line* ]]; then CNT_OCULT=$((CNT_OCULT+1)); return 0; fi
  case "$oct" in 2|3|6|7|47|170|189|"") ;; *) return 0 ;; esac   # "todos" = DML + SELECT/PL-SQL/CALL
  EXSEQ=$((EXSEQ+1))   # ordem de execução; EVA e EVD guardam o mesmo número (lacunas no filtro DML)
  printf -v ln '%4d %-6s %-13s %-10s r=%-5s %-8s %s%s' "$EXSEQ" "$lab" "$sqid" "$plh" "${r:-?}" "$el" "$txt" "$bv"
  EVA+=("$ln"); CNT_A=$((CNT_A+1))
  # cursor sem texto ("") também entra em DML: o painel não fica vazio com trace ativo
  case "$oct" in 2|6|7|189|"") EVD+=("$ln"); CNT_D=$((CNT_D+1)) ;; esac
}

# trc_ler <arquivo> <max bytes>: lê de T_OFF até <max> bytes novos e atualiza o estado.
# Retorna 1 se não conseguir ler o tamanho do arquivo e 2 se a leitura/parser falhou ou estourou
# 5 s (nada é aplicado nem o offset avança, então o próximo ciclo tenta de novo sem duplicar).
# O arquivo já deve ter sido validado.
trc_ler() {
  local f=$1 max=$2 sz len adv=0 tag a b c d g out
  sz=$(stat -c %s -- "$f" 2>/dev/null)
  [[ "$sz" =~ ^[0-9]+$ ]] || return 1
  if [ "$T_OFF" -lt 0 ]; then
    T_OFF=0; T_SKIP=0; [ "$max" -ge 2097152 ] || max=2097152
    if [ "$sz" -gt 2097152 ]; then T_OFF=$((sz-2097152)); T_SKIP=1; fi   # leitura inicial: cauda de 2 MB
  elif [ "$sz" -lt "$T_OFF" ]; then
    T_OFF=0; T_SKIP=0; T_SQL=(); T_OCT=(); T_SID=(); EVA=(); EVD=(); EXSEQ=0; CNT_OCULT=0   # truncado/rotacionado
  fi
  len=$((sz-T_OFF))
  [ "$len" -gt 0 ] || return 0
  [ "$len" -le "$max" ] || len=$max
  # só ASCII imprimível (mais TAB e LF): o texto do .trc é dado do cliente e não pode levar escape ao terminal
  out=$("${TMO5[@]}" tail -c +$((T_OFF+1)) -- "$f" 2>/dev/null | head -c "$len" \
        | LC_ALL=C "${TMO5[@]}" awk -v tam="$len" -v skip1="$T_SKIP" "$AWK_TRC" \
        | LC_ALL=C tr -cd '\011\012\040-\176')
  [[ "$out" == "OFF|"* || "$out" == *$'\n'"OFF|"* ]] || return 2   # sem OFF: awk morreu ou estourou
  while IFS='|' read -r tag a b c d g; do   # g = resto da linha (texto ou binds, pode ter "|")
    case "$tag" in
      P) T_SQL[$a]=$g; T_OCT[$a]=$b
         if [[ "$c" =~ ^[0-9a-z]{13}$ ]]; then T_SID[$a]=$c; else T_SID[$a]=""; fi ;;
      X) ev_add "$a" "$b" "$c" "$d" "$g" ;;
      OFF) [[ "$a" =~ ^[0-9]+$ ]] && adv=$a ;;
    esac
  done <<< "$out"
  T_SKIP=0
  if [ "$adv" -gt 0 ]; then T_OFF=$((T_OFF+adv))
  elif [ "$len" -ge "$max" ]; then T_OFF=$((T_OFF+len)); T_SKIP=1   # bloco maior que o lote: pula e descarta a linha cortada
  fi
  [ "${#EVA[@]}" -le 200 ] || EVA=("${EVA[@]: -200}")
  [ "${#EVD[@]}" -le 200 ] || EVD=("${EVD[@]: -200}")
  [ "${#T_SQL[@]}" -le 5000 ] || { T_SQL=(); T_OCT=(); T_SID=(); }   # limite de memória: cursores viram "sem texto"
  return 0
}

# =====================================================================
# 5. ESTRUTURA COMUM DAS VIEWS (estado, despacho, abas, quadro, ajuda)
# =====================================================================
# Cada view N (1 a 5) é um conjunto de funções com prefixo vN_ (vdisp chama a da view atual):
#   refresh  consulta o banco (chamada a cada SEG s, em r, ou quando uma ação pede)
#   tick     trabalho barato a cada 0,5 s com dados em memória (sem sqlplus)
#   draw <B> desenha exatamente B linhas do corpo
#   key <K>  trata a tecla K; retorna 1 se ignorou
#   hint     define VHINT (próxima ação sugerida, mostrada na linha de status)
#   keys     define VKEYS (teclas da view, mostradas no rodapé)
#   help     imprime a seção "Esta view" da ajuda (a folha de teclas única vem de hfolha)
# pausa = tecla p (do usuário); pausa_auto = posta pelo timeout da consulta (motivo em pausa_mot), zera ao trocar de aba
pausa_auto=0; pausa_mot=""
view=1; msg=""; erro=""; pausa=0; need=1; tick=1; forcar=0; last_ref=0; seg=5; u=""
HINT_OFF=0; VHINT=""; VKEYS=""; KEY=""; ANS=""
inmenu=0; mcur=1; MENU_ID=""; AVISOS=""; PU=""   # menu inicial: ativo, cursor (1-5, 6 = Sair), id, avisos de entrada já dados, usuário lido

vdisp() {
  local fn=$1
  shift
  "v${view}_${fn}" "$@"
}

# Rodapé global (linha A, igual em todas as views) e linhas B do menu. {t} = tecla em destaque; {!t} = altera banco/disco.
FOOT_A=' {↑↓} {PgUp}/{Dn}  {p} pausa  {r} atualiza  {+}/{-} tempo  {0} menu  {1}-{5}/{Tab}  {h} ajuda  {q} sai'
MENU_FA=' {↑↓} {Enter} escolhe   {1}-{5} direto   {u} usuário   {h} ajuda   {q} sai'
MENU_FB=' {0}/{q} sai do monitor   (dentro das views, {0} volta a este menu)'

# mudar_view <1-5>: abre a view (e fecha o menu). Views 1, 3, 4 e 5 precisam do usuário: sem ele, pede (pede_usuario);
# cancelado, permanece onde está. Nas views 3, 4 e 5 dá um aviso de entrada, uma vez por view e por sessão do monitor.
mudar_view() {
  local nv=$1
  case "$nv" in 1|3|4|5) [ -n "$u" ] || pede_usuario || return 1 ;; esac
  [ -z "$PU" ] || { usuario_set "$PU"; PU=""; }
  view=$nv; inmenu=0; msg=""; need=1; tick=1; forcar=1; F_CLEAR=1
  pausa_auto=0; pausa_mot=""   # a pausa por consulta lenta é da aba que estourou, não da nova
  PSTAT="(m consulta as policies)"   # estado de policy de consulta antiga não vale em outra visita
  lst_reset
  case "$nv" in
    3|4|5)
      if [[ "$AVISOS" != *"$nv"* ]]; then
        AVISOS+=$nv
        if [ "$nv" -eq 5 ]; then msg="Aviso: policy grava DML e binds no AUDSYS; persiste ao sair; pede CONFIRMA."
        else msg="Aviso: trace grava binds reais no .trc (dado sensível); pede CONFIRMA."; fi
      fi ;;
  esac
  return 0
}

# menu_abrir (tecla 0): volta ao menu sem apagar usuário, TRACED nem a view atual (o cursor abre nela).
menu_inicial() { mcur=${1:-1}; inmenu=1; msg=""; F_CLEAR=1; }   # abre o menu com o cursor na opção dada
menu_abrir() { menu_inicial "$view"; }

# usuario_set <usuário já validado>: troca o usuário e zera todo o estado que dependia do anterior.
usuario_set() {
  u=$1
  sids=(); sers=(); osu=(); prg=(); mch=(); sta=(); sqi=(); sec=(); spd=(); trc=(); tf=()
  n=0; non=0; tot=0; selsid=""; selser=""; selidx=-1; top=0
  T_KEY=""; T_OFF=-1; T_SQL=(); T_OCT=(); T_SID=(); EVA=(); EVD=(); PMSG=""; EXSEQ=0; CNT_OCULT=0
  osf=""   # filtro OSUSER do usuário anterior não vale para o novo
  PSTAT="(m consulta as policies)"
  lst_reset
  erro=""; msg="Usuário: $u"; need=1; forcar=1
}

# pede_usuario: lê o usuário na linha de status. "?" lista até 9 usuários com sessão (um dígito escolhe).
# Retorna 0 com o nome em PU (maiúsculas); 1 com msg (vazio = cancelado; inválido duas vezes). Valor vindo do
# banco passa por re_user e san antes de ser usado ou exibido.
pede_usuario() {
  local nu dest="cancela" pr pr0 pe="" tent=0 lst=0 i m out rc t a b s sep ok
  local -a UN=() UC=() LL=() STY=()
  [ "$inmenu" -ne 1 ] || dest="volta ao menu"
  PU=""
  pr0=" Usuário (vazio $dest; ? lista os com sessão ativa): "; pr=$pr0
  while :; do
    # linhas de apoio logo acima da pergunta (aviso e lista), como no confirma_forte
    LL=(); STY=()
    if [ -n "$pe" ]; then LL+=("$pe"); STY+=("$S_ERR"); pe=""; fi
    if [ "$lst" -eq 1 ]; then
      s=" "; sep=""
      for ((i = 0; i < ${#UN[@]}; i++)); do
        t="$((i+1)) ${UN[i]} (${UC[i]})"
        if [ -n "$sep" ] && [ $((${#s}+${#sep}+${#t})) -gt "$W" ]; then LL+=("$s"); STY+=(0); s=" $t"; else s+="$sep$t"; fi
        sep="   "
      done
      LL+=("$s"); STY+=(0)
    fi
    m=${#LL[@]}
    for ((i = 0; i < m; i++)); do
      printf '\033[%d;1H\033[K\033[%sm%s\033[0m' "$((rows-2-m+i))" "${STY[i]}" "${LL[i]}"
    done
    le_linha "$pr"; nu=$ANS
    if [ -z "$nu" ]; then msg="Cancelado: nada alterado."; return 1; fi
    if [ "$nu" = '?' ]; then
      UN=(); UC=(); lst=0; pr=$pr0
      out=$(run_sql "select 'U|' || username || '|' || n from (select username, count(*) n from v\$session where username is not null and type = 'USER' group by username order by 2 desc, 1) where rownum <= 9;" 2>&1); rc=$?
      if [ $rc -eq 0 ]; then
        while IFS='|' read -r t a b; do
          [ "$t" = U ] || continue
          [[ "$a" =~ $re_user && "$b" =~ ^[0-9]+$ ]] || continue
          UN+=("$(san "$a")"); UC+=("$b")
        done <<< "$out"
      fi
      if [ "${#UN[@]}" -eq 0 ]; then pe="ERRO: não consegui listar os usuários; digite o nome."
      else lst=1; pr=" Número ou nome (vazio $dest): "; fi
      continue
    fi
    ok=0
    if [ "$lst" -eq 1 ] && [[ "$nu" =~ ^[0-9]$ ]]; then
      if [ "$nu" -ge 1 ] && [ "$nu" -le "${#UN[@]}" ]; then PU=${UN[nu-1]}; ok=1; fi
    elif [[ "$nu" =~ $re_user ]]; then PU=${nu^^}; ok=1; fi
    [ "$ok" -eq 0 ] || return 0
    tent=$((tent+1))
    if [ "$tent" -ge 2 ]; then msg="ERRO: usuário inválido (letras, dígitos, _ \$ #); nada alterado."; return 1; fi
    pe="ERRO: usuário inválido (letras, dígitos, _ \$ #); tente de novo."
  done
}

# Ações comuns, chamadas pelo key de cada view que as aceita.
k_pausa() {
  # a linha de status mostra "PAUSADO (p retoma)" enquanto houver pausa; p retoma as duas
  if [ "$pausa" -eq 0 ] && [ "$pausa_auto" -eq 0 ]; then pausa=1; msg=""
  else pausa=0; pausa_auto=0; pausa_mot=""; msg="Retomado."; fi
}
# pequeno: terminal abaixo do mínimo (15 linhas, 60 colunas); abaixo disso a tela e as quebras de linha não cabem.
pequeno() { [ "$rows" -lt 15 ] || [ "$cols" -lt 60 ]; }
# k_usuario (tecla u das views 1, 3, 4 e 5): pede e troca o usuário com o reset completo do estado.
k_usuario() {
  if pede_usuario; then usuario_set "$PU"; PU=""; fi
}
k_intervalo() {   # +1 aumenta, -1 diminui; passo 1 até 10, depois 5
  if [ "$1" -gt 0 ]; then
    if [ "$seg" -lt 10 ]; then seg=$((seg+1)); else seg=$((seg+5)); fi
    [ "$seg" -le 3600 ] || seg=3600
  else
    if [ "$seg" -le 10 ]; then seg=$((seg-1)); else seg=$((seg-5)); fi
    [ "$seg" -ge 1 ] || seg=1
  fi
  msg="Intervalo: $seg s."
}
k_atualiza() { msg="Atualizando..."; draw; need=1; forcar=1; }

# tabs: primeira linha, com a view atual em reverso e negrito.
tabs() {
  local i s=" " plain=" " t
  for ((i = 1; i <= NVIEWS; i++)); do
    if [ "$i" -eq "$view" ]; then t="[$i ${VNAME[i]}]"; s+="${C_BLD}${C_REV}${t}${C_RST}"
    else t="$i ${VNAME[i]}"; s+="$t"; fi
    plain+="$t"
    if [ "$i" -lt "$NVIEWS" ]; then s+="  "; plain+="  "; fi
  done
  if [ "${#plain}" -le "$W" ]; then emit_raw "$s"; else emit "$plain" 1; fi
}

# draw: abas (ou o título do menu), corpo (rows-4 linhas nas views, rows-3 no menu), status com a próxima
# ação e rodapé de 2 linhas (A global, B da view). Total = rows. Mínimo de 15 linhas.
draw() {
  local s sty=1 fa fb
  F=""
  if [ "$inmenu" -eq 1 ]; then
    if pequeno; then emit " terminal pequeno: mínimo 60x15 (q sai)"; flush; return 0; fi
    menu_draw "$((rows-3))"; menu_hint
    fa=$MENU_FA; fb=$MENU_FB
  else
    tabs
    if pequeno; then emit " terminal pequeno: mínimo 60x15 (q sai)"; flush; return 0; fi
    vdisp draw "$((rows-4))"
    vdisp hint; vdisp keys
    fa=$FOOT_A; fb=$VKEYS
  fi
  s=$msg
  # pausa fixa no início do status (fora de confirmações: lá o [s/N] fica no início)
  if [ "$inmenu" -eq 0 ] && [ "$HINT_OFF" -eq 0 ] && [ $((pausa+pausa_auto)) -gt 0 ]; then
    s="PAUSADO (p retoma)${pausa_mot:+: $pausa_mot}${s:+ | $s}"
  fi
  if [ -n "$erro" ]; then s="${s:+$s | }$erro"; sty=$S_ERR; fi
  [[ "$msg" != ERRO* ]] || sty=$S_ERR
  if [ "$HINT_OFF" -eq 0 ] && [ -n "$VHINT" ]; then s="${s:+$s | }próximo: $VHINT"; fi
  emit " $s" "$sty"
  emit_k "$fa" 7
  emit_k "$fb" 7
  flush
}

# tecla_nada <msg anterior>: tecla sem função na view/modo (ou Caps Lock); não sobrescreve erro recente.
tecla_nada() {
  case "$1" in ERRO*|RECUSADO*) msg=$1; return 0 ;; esac
  if [[ "$KEY" == [\ -~] ]]; then msg="Tecla $KEY sem função aqui (Caps Lock?)."; else msg="Tecla sem função aqui."; fi
}

# ajuda (h): folha de teclas única + o que é específico da view (ou do menu). Até 24 linhas, sem quebra no fim.
ajuda() {
  local _x
  printf '\033[H\033[2J'
  if [ "$inmenu" -eq 1 ]; then printf '%s AJUDA - menu inicial%s\n' "$C_BLD" "$C_RST"
  else printf '%s AJUDA - view %s %s%s\n' "$C_BLD" "$view" "${VNAME[view]}" "$C_RST"; fi
  hfolha
  if [ "$inmenu" -eq 1 ]; then menu_help; else vdisp help; fi
  printf ' Tecle qualquer coisa para voltar.'
  IFS= read -rsn1 _x
  if [ "$_x" = $'\e' ]; then while IFS= read -rsn1 -t 0.02 _x; do :; done; fi   # resto da sequência (seta, F1...)
  F_CLEAR=1
}

hsec() { printf '%s%s%s\n' "$C_BLD" "$1" "$C_RST"; }

# hl <fonte com {tecla}>: imprime uma linha de ajuda com as teclas em destaque.
hl() { kfmt "$1"; printf '%s\n' "$KC"; }

# hfolha: a folha de teclas, a mesma em todas as views e no menu.
hfolha() {
  hl " Mover  : {↑↓} {PgUp}/{PgDn} ({k}/{j})   View: {1}-{5} ou {Tab}   {0} menu   {h} ajuda   {q} sai"
  hl " Tempo  : {p} pausa   {r} atualiza   {+}/{-} intervalo"
  hl " Filtro : {f} DML/todos (V1,V5)   {o} osuser (V1)   {u} usuário (V1,3,4,5)"
  hl " Modo   : {m} eventos/policies (V5)"
  hl " Liga   : {!t} trace (V1,V3,V4)   {!c} policy (V5)   {n} digita valor (V3,V4)"
  hl " Desliga: {!d} trace (V1,V2)"
  hl " Arquivo: {v} resumo   {b} tkprof   {a} caminho do .trc (V1)"
  hl " Apaga  : {!X} limpa .trc (V1)   {!X} remove policy (V5)"
  hl " {!} = altera banco ou disco; sempre pede confirmação (s/N ou CONFIRMA)."
}

# ---------- menu inicial (sem argumentos; a tecla 0 volta aqui) ----------
MN_T=("" "Sessões por usuário" "Traces ativos" "Serviço/Módulo/Ação" "Client ID" "Unified Audit")
MN_D=("" "Sessões de um usuário e SQL ao vivo do .trc."
         "Lista os traces ligados no banco e desliga."
         "Liga trace para sessões futuras de um serviço."
         "Liga trace por CLIENT_IDENTIFIER da aplicação."
         "Eventos de DML do usuário; policies de auditoria.")
MN_Q=("" "Quando: investigar uma sessão agora.   {!}Risco: liga trace (binds reais)."
         "Quando: achar trace esquecido.   Risco: {!}desliga (s/N). Não pede usuário."
         "Quando: app sem client_id.   {!}Risco: muitas sessões, muitos .trc."
         "Quando: a app define o id.   {!}Risco: binds reais; pede CONFIRMA."
         "Quando: auditar sem .trc.   {!}Risco: policy persiste no AUDSYS.")

# menu_draw <B>: exatamente B linhas. Com menos de 20 linhas só a 1ª linha de cada opção.
menu_draw() {
  local B=$1 full=0 i n=0 s now t pre sty pad
  [ "$rows" -lt 20 ] || full=1
  printf -v now '%(%H:%M:%S)T' -1
  printf -v s ' Trace Monitor v2  -  Oracle 19c   %s' "$MENU_ID"
  printf -v s '%-*.*s%s' "$((W-8))" "$((W-8))" "$s" "$now"
  emit "$s" 1; n=1
  if [ "$full" -eq 1 ]; then emit ""; n=$((n+1)); fi
  emit " Escolha o que acompanhar (número, ou ↑↓ + Enter):"; n=$((n+1))
  if [ "$full" -eq 1 ]; then emit ""; n=$((n+1)); fi
  for i in 1 2 3 4 5 6; do
    if [ "$i" -eq "$mcur" ]; then pre=" {>} "; sty=7; else pre="   "; sty=""; fi
    if [ "$i" -le 5 ]; then
      t=${MN_T[i]}; printf -v pad '%*s' "$((23-${#t}))" ''; t=$t$pad
      emit_k "$pre{$i}  $t${MN_D[i]}" $sty; n=$((n+1))
      if [ "$full" -eq 1 ]; then emit_k "      ${MN_Q[i]}" $sty; n=$((n+1)); fi
    else
      emit_k "$pre{0}  Sair                                       (q também sai)" $sty; n=$((n+1))
    fi
  done
  while [ "$n" -lt $((B-1)) ]; do emit ""; n=$((n+1)); done
  printf -v s ' usuário: %s    intervalo: %s s (+/- ajusta dentro das views)' "${u:-(nenhum)}" "$seg"
  emit "$s"
}

# menu_hint: a dica acompanha o cursor.
menu_hint() {
  case "$mcur" in
    6) VHINT="Enter sai do monitor" ;;
    2) VHINT="Enter abre a view 2 (não pede usuário)" ;;
    *) if [ -n "$u" ]; then VHINT="Enter abre a view $mcur (usuário $u)"
       else VHINT="Enter abre a opção; 1-5 escolhe direto; u define o usuário"; fi ;;
  esac
}

# menu_key <K>: retorna 1 se a tecla não é do menu.
menu_key() {
  if pequeno; then
    case "$1" in
      q|0) exit 0 ;;
      ENTER) ;;
      *) msg="terminal pequeno: aumente a janela (mínimo 60x15)" ;;
    esac
    return 0
  fi
  case "$1" in
    q|0) exit 0 ;;
    UP) [ "$mcur" -le 1 ] || mcur=$((mcur-1)) ;;
    DOWN) [ "$mcur" -ge 6 ] || mcur=$((mcur+1)) ;;
    PGUP) mcur=1 ;;
    PGDN) mcur=6 ;;
    ENTER) if [ "$mcur" -eq 6 ]; then exit 0; else mudar_view "$mcur"; fi ;;
    [1-5]) mudar_view "$1" ;;
    u) k_usuario ;;
    h) ajuda ;;
    *) return 1 ;;
  esac
  return 0
}

menu_help() {
  hsec "Opções"
  hl "  {1} Sessões do usuário: lista, liga/desliga trace e SQL ao vivo do .trc."
  hl "  {2} Traces ativos: lista DBA_ENABLED_TRACES e desliga (s/N). Não pede usuário."
  hl "  {3} Serviço/Módulo/Ação: liga trace das sessões futuras (CONFIRMA)."
  hl "  {4} Client ID: liga trace por CLIENT_IDENTIFIER (CONFIRMA)."
  hl "  {5} Unified Audit: eventos de DML do usuário e a policy MONITOR_DML_<usuário>."
  hl "  {u} define ou troca o usuário (? lista os que têm sessão); {0} ou {q} sai."
  hsec "Aviso"
  echo "  Ao sair, o monitor desliga os traces que ligou (exceto policy de audit)."
}

# =====================================================================
# 6. VIEWS
# =====================================================================

# ---------- view 1: Sessões (usuário + sessões + trace + SQL ao vivo) ----------
sids=(); sers=(); osu=(); prg=(); mch=(); sta=(); sqi=(); sec=(); spd=(); trc=(); tf=()
n=0; non=0; tot=0; selsid=""; selser=""; selidx=-1; top=0; LH=5
iname=""; ihost=""; iver=""; istart=""
osf=""; modo=dml; PMSG=""

# v1_refresh: UMA chamada ao sqlplus (instância + lista). Erro vira aviso e mantém os dados anteriores.
# Durante o sqlplus (normalmente < 1 s) as teclas ficam no buffer do terminal e são lidas depois.
v1_refresh() {
  local out rc err filt="" t a b c d e f g h i j k jj
  [ -z "$osf" ] || filt="and upper(s.osuser) = upper('$osf')"
  out=$(run_sql "select 'I|' || i.instance_name || '|' || i.host_name || '|' || i.version || '|' || to_char(i.startup_time, 'YYYY-MM-DD HH24:MI') from v\$instance i;
select linha from (
select 'S|' || s.sid || '|' || s.serial# || '|' ||
       substr(translate(s.osuser,  '|'||chr(10)||chr(13)||chr(9), '    '), 1, 30) || '|' ||
       substr(translate(s.program, '|'||chr(10)||chr(13)||chr(9), '    '), 1, 40) || '|' ||
       substr(translate(s.machine, '|'||chr(10)||chr(13)||chr(9), '    '), 1, 40) || '|' ||
       s.status || '|' || s.sql_id || '|' || s.last_call_et || '|' || p.spid || '|' ||
       decode(s.sql_trace, 'ENABLED', 'ON', 'OFF') || '|' ||
       translate(p.tracefile, '|'||chr(10)||chr(13)||chr(9), '    ') as linha
  from v\$session s left join v\$process p on p.addr = s.paddr
 where s.username = '$u' $filt
 order by s.osuser, s.sid
) where rownum <= 500;" 'set linesize 1000' 2>&1); rc=$?
  last_ref=$SECONDS
  if [ $rc -ne 0 ] || [[ "$out" != "I|"* && "$out" != *$'\n'"I|"* ]] || printf '%s\n' "$out" | grep -qE '^(ORA|SP2)-[0-9]+:|^ERRO:'; then
    err=$(printf '%s\n' "$out" | grep -E '^(ORA|SP2)-|^ERRO:' | head -2 | tr '\n' ' ')
    erro="Falha ao consultar (mantendo dados anteriores): ${err:-código $rc}"
    # timeout (mesmo critério do q_run): pausa automática, para não repetir a cada intervalo
    case "$out" in *"excedeu 20 s"*) pausa_auto=1; pausa_mot="consulta lenta" ;; esac
    return 0
  fi
  erro=""; pausa_auto=0; pausa_mot=""   # como no q_run: só a pausa automática sai
  sids=(); sers=(); osu=(); prg=(); mch=(); sta=(); sqi=(); sec=(); spd=(); trc=(); tf=(); n=0; non=0
  while IFS='|' read -r t a b c d e f g h i j k; do
    case "$t" in
      I) iname=$a; ihost=$b; iver=$c; istart=$d ;;
      S) [[ "$a" =~ ^[0-9]+$ && "$b" =~ ^[0-9]+$ ]] || continue
         sids[n]=$a; sers[n]=$b; osu[n]=$c; prg[n]=$d; mch[n]=$e; sta[n]=$f; sqi[n]=$g; sec[n]=$h; spd[n]=$i; trc[n]=$j; tf[n]=$k
         [ "$j" != ON ] || non=$((non+1))
         n=$((n+1)) ;;
    esac
  done <<< "$out"
  tot=$n; [ "$n" -lt 500 ] || tot="500+"
  selidx=-1
  if [ "$n" -gt 0 ]; then
    if [ -n "$selsid" ]; then
      jj=0
      while [ "$jj" -lt "$n" ]; do
        if [ "${sids[jj]}" = "$selsid" ] && [ "${sers[jj]}" = "$selser" ]; then selidx=$jj; break; fi
        jj=$((jj+1))
      done
      [ "$selidx" -ge 0 ] || msg="Sessão selecionada sumiu ou o SERIAL# mudou; cursor na primeira linha."
    fi
    if [ "$selidx" -lt 0 ]; then selidx=0; selsid=${sids[0]}; selser=${sers[0]}; fi
  else
    selsid=""; selser=""
  fi
  return 0
}

# v1_tick: atualiza o estado do painel (lê só os bytes novos do .trc da sessão selecionada).
v1_tick() {
  local f key sz rc
  PMSG=""
  if [ "$selidx" -lt 0 ]; then PMSG="nenhuma sessão selecionada"; return 0; fi
  f=${tf[selidx]}
  key="$selsid,$selser,$f"
  if [ "$key" != "$T_KEY" ]; then
    T_KEY=$key; T_OFF=-1; T_SKIP=0; T_SQL=(); T_OCT=(); T_SID=(); EVA=(); EVD=(); CNT_A=0; CNT_D=0
    EXSEQ=0; CNT_OCULT=0
  fi
  if [ -z "$f" ]; then PMSG="sessão sem tracefile (sem processo em V\$PROCESS)"; return 0; fi
  if ! trc_nome_ok "$f" ora || [ -L "$f" ]; then PMSG="tracefile inválido"; return 0; fi
  if [ ! -e "$f" ]; then
    if [ "${trc[selidx]}" = ON ]; then
      if [[ "${sec[selidx]}" =~ ^[0-9]+$ ]]; then PMSG="trace ON; arquivo ainda não existe: a sessão está ociosa há ${sec[selidx]} s; ele só aparece quando ela executar um SQL"
      else PMSG="trace ON; arquivo ainda não existe: ele só aparece quando a sessão executar um SQL"; fi
    else PMSG="trace desligado: tecle t para ligar"; fi
    return 0
  fi
  [ -f "$f" ] || { PMSG="tracefile inválido"; return 0; }
  sz=$(stat -c %s -- "$f" 2>/dev/null)
  if [ "$sz" = 0 ] && [ "${trc[selidx]}" != ON ]; then PMSG="trace desligado: tecle t para ligar"; return 0; fi
  # trace OFF e .trc antigo: começa do fim do arquivo, para não mostrar histórico como "ao vivo"
  if [ "$T_OFF" -lt 0 ] && [ "${trc[selidx]}" != ON ] && [[ "$sz" =~ ^[0-9]+$ ]]; then T_OFF=$sz; fi
  trc_ler "$f" 262144; rc=$?   # lote de 256 KB por tick (a leitura inicial, na cauda, é de até 2 MB)
  if [ $rc -eq 1 ]; then PMSG="falha ao ler o tracefile"
  elif [ $rc -eq 2 ]; then erro="Leitura do .trc falhou ou excedeu 5 s; tentando de novo no próximo ciclo."
  elif [ "${trc[selidx]}" != ON ] && [ "${#EVA[@]}" -eq 0 ] && [ "${#EVD[@]}" -eq 0 ]; then PMSG="trace desligado: tecle t para ligar"
  fi
  return 0
}

# v1_draw <B> (B = rows-4): 2 linhas de cabeçalho, título das colunas, legenda, lista, indicador de rolagem,
# 2 linhas de título do painel e o painel (7 linhas fixas + lista + painel = B; com 15 linhas: lista 2, painel 2).
v1_draw() {
  local B=$1 R j rr mk s now wo wp wm av nA nB cnt st pz curkey PH pre mid mid1 stx tx plain pad cst ctr oc
  local -a V=()
  R=$((B-7))
  LH=$n; [ "$LH" -ge 1 ] || LH=1
  [ "$LH" -le $((R/2)) ] || LH=$((R/2))
  if [ "$selidx" -ge 0 ]; then
    [ "$selidx" -ge "$top" ] || top=$selidx
    [ "$selidx" -lt $((top+LH)) ] || top=$((selidx-LH+1))
  fi
  [ $((top+LH)) -le "$n" ] || top=$((n-LH))
  [ "$top" -ge 0 ] || top=0

  # cabeçalho
  if [ -n "$iname" ]; then printf -v s ' %s @ %s   Oracle %s   desde %s' "$iname" "$ihost" "$iver" "$istart"
  else s=' (instância ainda não consultada)'; fi
  emit "$s" 1
  printf -v now '%(%H:%M:%S)T' -1
  pz=""; [ $((pausa+pausa_auto)) -eq 0 ] || pz="   [PAUSADO]"
  printf -v s ' usuário %s%s   osuser %s   %s   a cada %ss   sessões %s   trace ON %s' "$u" "$pz" "${osf:-*}" "$now" "$seg" "$tot" "$non"
  emit "$s"

  # lista: larguras ajustadas ao terminal (fixo = 63 colunas, o resto reparte OSUSER/PROGRAM/MACHINE,
  # mínimo 6 em OSUSER e 5 em PROGRAM/MACHINE). TRACE fica logo depois de SERIAL#, então nunca é cortado; em 80 colunas
  # o que não cabe é a cauda (SPID).
  wo=16; wp=22; wm=24; av=$((W-63))
  while [ $((wo+wp+wm)) -gt "$av" ]; do
    if [ "$wm" -gt 5 ]; then wm=$((wm-1)); elif [ "$wp" -gt 5 ]; then wp=$((wp-1)); elif [ "$wo" -gt 6 ]; then wo=$((wo-1)); else break; fi
  done
  printf -v s '  %-5s %-7s %-5s %-*s %-*s %-*s %-8s %-13s %6s %-8s' SID 'SERIAL#' TRACE "$wo" OSUSER "$wp" PROGRAM "$wm" MACHINE STATUS SQL_ID SEC SPID
  emit "$s" 1
  emit " ACTIVE=executando INACTIVE=ocioso  SEC=s da última chamada  TRACE ON/OFF=10046" 2
  j=$top; rr=0
  while [ "$j" -lt "$n" ] && [ "$rr" -lt "$LH" ]; do
    mk=' '; [ "$j" -ne "$selidx" ] || mk='>'
    printf -v pre '%s %-5s %-7s ' "$mk" "${sids[j]}" "${sers[j]}"
    printf -v tx '%-5s' "${trc[j]}"
    printf -v mid1 ' %-*s %-*s %-*s ' "$wo" "${osu[j]:0:wo}" "$wp" "${prg[j]:0:wp}" "$wm" "${mch[j]:0:wm}"
    printf -v stx '%-8s' "${sta[j]}"
    printf -v mid ' %-13s %6s %-8s' "${sqi[j]}" "${sec[j]}" "${spd[j]}"
    plain="$pre$tx$mid1$stx$mid"
    if [ "${#plain}" -le "$W" ]; then
      cst=$stx; [ "${sta[j]}" != ACTIVE ] || cst="${C_YEL}${stx}${C_FG}"
      ctr=$tx;  [ "${trc[j]}" != ON ] || ctr="${C_GRN}${tx}${C_FG}"
      if [ "$j" -eq "$selidx" ]; then
        printf -v pad '%*s' "$((W-${#plain}))" ''
        emit_raw "$pre$ctr$mid1$cst$mid$pad" 7
      else
        emit_raw "$pre$ctr$mid1$cst$mid"
      fi
    elif [ "$j" -eq "$selidx" ]; then emit "$plain" 7
    else emit "$plain"; fi
    j=$((j+1)); rr=$((rr+1))
  done
  if [ "$n" -eq 0 ]; then emit " nenhuma sessão de $u no momento"; rr=1; fi
  while [ "$rr" -lt "$LH" ]; do emit ""; rr=$((rr+1)); done
  nA=$top; nB=$((n-top-LH)); [ "$nB" -ge 0 ] || nB=0
  s=""
  [ "$nA" -eq 0 ] || s="  +$nA acima"
  [ "$nB" -eq 0 ] || s="$s  +$nB abaixo"
  emit "$s"

  # painel de SQL: título com o filtro (tecla f) e o aviso de que cada linha é um EXEC
  if [ "$modo" = dml ]; then st="filtro DML (INSERT/UPDATE/DELETE/MERGE)"; else st="filtro TODOS (DML + SELECT/PL-SQL/CALL)"; fi
  if [ "$selidx" -ge 0 ]; then
    curkey="$selsid,$selser,${tf[selidx]}"
    oc=""; [ "$CNT_OCULT" -eq 0 ] || oc=" ($CNT_OCULT DBMS_OUTPUT ocultos)"   # logo no início: o corte em W não o esconde
    printf -v s 'SQL ao vivo%s - SID %s SERIAL# %s - %s - uma linha por EXEC (cada execução)' "$oc" "$selsid" "$selser" "$st"
  else
    curkey=""; s="SQL ao vivo - $st - uma linha por EXEC (cada execução)"
  fi
  emit "$s" 1
  if [ "$selidx" -ge 0 ]; then emit " arquivo: ${tf[selidx]:-(sem tracefile)}" 2; else emit "" ; fi
  PH=$((R-LH))
  cnt=0
  if [ "$selidx" -lt 0 ]; then s="(use ↑/↓ para escolher uma sessão)"
  elif [ "$curkey" != "$T_KEY" ]; then s="(carregando; se estiver pausado, tecle r)"
  elif [ -n "$PMSG" ]; then s=$PMSG
  else
    if [ "$modo" = dml ]; then [ "${#EVD[@]}" -eq 0 ] || V=("${EVD[@]}"); else [ "${#EVA[@]}" -eq 0 ] || V=("${EVA[@]}"); fi
    cnt=${#V[@]}
    if [ "$cnt" -eq 0 ]; then s="(nenhum SQL desta classe até agora; tecle f para ver todos)"; fi
  fi
  if [ "$cnt" -eq 0 ]; then
    emit "$s"; j=1
    if [ "${#s}" -gt "$W" ] && [ "$PH" -ge 2 ]; then emit "  ${s:W}"; j=2; fi   # mensagem longa: segunda linha, sem cortar
  else
    j=$((cnt-PH)); [ "$j" -ge 0 ] || j=0
    st=0
    while [ "$j" -lt "$cnt" ]; do emit "${V[j]}"; j=$((j+1)); st=$((st+1)); done
    j=$st
  fi
  while [ "$j" -lt "$PH" ]; do emit ""; j=$((j+1)); done
}

# v1_hint: próxima ação sugerida pelo contexto.
v1_hint() {
  VHINT=""
  if [ "$n" -eq 0 ]; then VHINT="u troca usuário; o define filtro OSUSER"
  elif [ "$selidx" -lt 0 ]; then VHINT="↑↓ escolhe a sessão"
  elif [ "${trc[selidx]}" = ON ]; then VHINT="acompanhe os SQLs; v resumo; d desliga"
  elif trc_nome_ok "${tf[selidx]}" ora && [ -f "${tf[selidx]}" ]; then VHINT="v resumo; b tkprof; X só após a sessão sair (saída lista o rm)"
  else VHINT="t liga o trace da sessão"; fi
}

# Rodapé B da view 1: t liga com TRACE=OFF, d desliga com TRACE=ON (cada linha cabe em 79 colunas).
v1_keys() {
  if [ "$selidx" -ge 0 ] && [ "${trc[selidx]}" = ON ]; then
    VKEYS=" {!d} desl  {f} DML/todos  {o} osuser  {u} usuário  {v} resumo  {b} tkprof  {a} trc  {!X} apaga"
  else
    VKEYS=" {!t} liga  {f} DML/todos  {o} osuser  {u} usuário  {v} resumo  {b} tkprof  {a} trc  {!X} apaga"
  fi
}

# v1_mover <delta>: move o cursor; a seleção é guardada por SID+SERIAL#.
v1_mover() {
  local i
  [ "$n" -gt 0 ] || return 0
  i=$((selidx+$1))
  [ "$i" -ge 0 ] || i=0
  [ "$i" -lt "$n" ] || i=$((n-1))
  [ "$i" -ne "$selidx" ] || return 0
  selidx=$i; selsid=${sids[i]}; selser=${sers[i]}
  tick=1; forcar=1   # o painel da nova sessão atualiza já, mesmo pausado
}

# v1_acao_trace: liga ou desliga o trace da sessão selecionada, com s/N na linha de status.
v1_acao_trace() {
  local sid=${sids[selidx]} ser=${sers[selidx]} os rot verbo call out rc err stt perg tfa=${tf[selidx]}
  [[ "$sid" =~ ^[0-9]+$ && "$ser" =~ ^[0-9]+$ ]] || { msg="ERRO: SID/SERIAL# inválido."; return 0; }
  os=$(san "${osu[selidx]}")
  if [ "${trc[selidx]}" = ON ]; then
    rot=DISABLE; verbo=Desligar
    call="dbms_monitor.session_trace_disable(session_id=>$sid, serial_num=>$ser)"
    perg="Desligar trace de SID $sid SERIAL# $ser ($os)?"
  else
    rot=ENABLE; verbo=Ligar
    call="dbms_monitor.session_trace_enable(session_id=>$sid, serial_num=>$ser, waits=>TRUE, binds=>TRUE)"
    perg="Ligar trace de SID $sid SERIAL# $ser ($os): grava binds reais no .trc?"
  fi
  if ! confirma "$perg"; then msg="Cancelado: nada alterado."; return 0; fi
  msg="Executando SESSION_TRACE_$rot em SID $sid SERIAL# $ser..."
  HINT_OFF=1; draw; HINT_OFF=0
  # confere o par SID/SERIAL# e type='USER' no próprio bloco, antes do DBMS_MONITOR
  sinais_off   # Ctrl+C não sai entre ligar e registrar em TRACED
  out=$(run_sql "declare
  n number;
begin
  select count(*) into n from v\$session where sid = $sid and serial# = $ser and type = 'USER';
  if n <> 1 then raise_application_error(-20001, 'sessao inexistente (SERIAL# mudou) ou nao e do tipo USER'); end if;
  $call;
end;
/" 2>&1); rc=$?
  if [ $rc -ne 0 ] || printf '%s\n' "$out" | grep -qE '^(ORA|SP2)-[0-9]+:'; then
    err=$(printf '%s\n' "$out" | grep -E '^(ORA|SP2)-|^ERRO:' | head -1)
    err=${err#ERRO: }
    msg="ERRO: ${err:-sqlplus falhou (código $rc)}"
    # tempo esgotado no ENABLE: o trace pode ter sido ligado; fica em TRACED (aviso de saída)
    if [ "$rot" = ENABLE ] && interrompido "$out" "$rc"; then
      traced_add "$sid" "$ser"
      if trc_nome_ok "$tfa" ora && [[ "$tfa" == /* ]]; then gerados_add "$tfa"; fi
      msg="$msg | estado desconhecido: confira na view 1 (coluna TRACE)"
    fi
    sinais_on; return 0
  fi
  # trace ligado: o .trc (validado; pode ainda não existir) entra no rm pronto da saída
  if [ "$rot" = ENABLE ] && trc_nome_ok "$tfa" ora && [[ "$tfa" == /* ]]; then gerados_add "$tfa"; fi
  if [ "$rot" = ENABLE ]; then traced_add "$sid" "$ser"; verbo=ligado; else traced_del "$sid" "$ser"; verbo=desligado; fi
  sinais_on
  v1_refresh; forcar=1; tick=1
  if [ -n "$erro" ]; then
    msg="OK: trace $verbo em SID $sid SERIAL# $ser; estado não confirmado."
  elif [ "$selidx" -ge 0 ] && [ "${sids[selidx]}" = "$sid" ] && [ "${sers[selidx]}" = "$ser" ]; then
    if [ "${trc[selidx]}" = ON ]; then stt=ENABLED; else stt=DISABLED; fi
    msg="OK: trace $verbo em SID $sid SERIAL# $ser (SQL_TRACE=$stt)."
  else
    msg="OK: trace $verbo em SID $sid SERIAL# $ser; sessão fora da lista."
  fi
  return 0
}

# ---------- arquivos do trace (v resumo, b tkprof, X limpar): mesmas regras do ver/limpar da v1 ----------
TRC_F=""; TRC_B=""

# SQL DML de dep=0 e os valores de bind do mesmo cursor (mesmo awk do `ver` da v1; tudo vai a _resumo.txt).
AWK_RESUMO='
  /^PARSING IN CURSOR/ {
    cur=$4; match($0,/oct=[0-9]+/); oct=substr($0,RSTART+4,RLENGTH-4)
    match($0,/dep=[0-9]+/); dep=substr($0,RSTART+4,RLENGTH-4)
    dml[cur]=(dep==0 && (oct==2||oct==3||oct==6||oct==7||oct==189))
    intxt=dml[cur]; if (intxt) print "== SQL " $0; next }
  /^END OF STMT/ { if (intxt) print ""; intxt=0; next }
  intxt { print; next }
  /^BINDS #/ { c=$2; sub(/:$/,"",c); inb=dml[c]; if (inb) print "-- binds " c; next }
  /^ / { if (inb && $0 ~ /^ +value=/) print $0; next }
  { inb=0 }
'

# pager_abrir <arquivo>: mostra no less, fora do modo do monitor. O chamador já pôs em msg o resultado
# da ação; sem less, msg só ganha o aviso. Ctrl+C e Ctrl+Z ficam neutros (um less parado travaria o monitor).
pager_abrir() {
  local f=$1 sv=$OLD_STTY
  if ! command -v less >/dev/null 2>&1; then msg="${msg:+$msg | }abra com cat/less fora do monitor"; return 0; fi
  term_restaurar
  stty susp undef 2>/dev/null
  trap '' INT
  # sem -r/-R: escape de terminal vira ^X; LESSSECURE desliga shell escape e edição; LESS= zera opções do ambiente
  LESS= LESSSECURE=1 LESSOPEN= LESSCLOSE= less -S "-Pq sai do visualizador e volta ao monitor" -- "$f"
  trap 'exit 130' INT
  term_entrar; OLD_STTY=$sv                # term_entrar guardaria o stty já alterado (susp)
  F_CLEAR=1; need=1; RESIZE=1
}

# v1_arq <arquivo>: 0 = arquivo comum do usuário atual; 1 = não existe; 2 = link ou outro tipo (msg com o motivo).
v1_arq() {
  [ ! -L "$1" ] || { msg="RECUSADO: link simbólico: ${1##*/}"; return 2; }
  [ -e "$1" ] || return 1
  if [ -f "$1" ] && [ -O "$1" ]; then return 0; fi
  msg="RECUSADO: não é arquivo comum do usuário atual: ${1##*/}"; return 2
}

# v1_trc_alvo <1|0>: valida o tracefile da sessão selecionada (nome *_ora_*.trc, caminho absoluto, diretório
# canonizado com cd -P) e define TRC_F (caminho canônico) e TRC_B (sem .trc). 1 exige que o .trc exista.
# Retorna 1 e deixa o motivo em msg.
v1_trc_alvo() {
  local f=${tf[selidx]} d nome rc
  TRC_F=""; TRC_B=""
  if [ -z "$f" ]; then msg="ERRO: sessão sem tracefile (sem processo em V\$PROCESS)."; return 1; fi
  if ! trc_nome_ok "$f" ora || [[ "$f" != /* ]]; then msg="RECUSADO: tracefile inválido."; return 1; fi
  v1_arq "$f"; rc=$?
  [ $rc -ne 2 ] || return 1
  if [ $rc -eq 1 ] && [ "$1" = 1 ]; then msg="ERRO: o arquivo de trace ainda não existe."; return 1; fi
  d=$(cd -P -- "$(dirname -- "$f")" 2>/dev/null && pwd -P)
  nome=${f##*/}
  if [ -z "$d" ] || ! trc_nome_ok "$d/$nome" ora; then msg="RECUSADO: diretório do tracefile inválido."; return 1; fi
  TRC_F="$d/$nome"; TRC_B="$d/${nome%.trc}"
  return 0
}

# v1_acao_resumo (v): gera _tkprof.txt e _resumo.txt (se ainda não existem) e abre o resumo.
v1_acao_resumo() {
  local tk rs a b rc out rg=0
  v1_trc_alvo 1 || return 0
  tk="${TRC_B}_tkprof.txt"; rs="${TRC_B}_resumo.txt"
  v1_arq "$tk"; a=$?; [ $a -ne 2 ] || return 0
  v1_arq "$rs"; b=$?; [ $b -ne 2 ] || return 0
  if [ $a -eq 0 ] && [ $b -eq 0 ]; then
    if ! [ "$TRC_F" -nt "$rs" ]; then msg="OK: resumo aberto: ${rs##*/}."; pager_abrir "$rs"; return 0; fi
    # o .trc cresceu depois do resumo: com s, apaga os 2 (já validados) e gera de novo pelo caminho noclobber
    if ! confirma "Resumo desatualizado; gerar de novo?"; then
      msg="OK: resumo antigo aberto: ${rs##*/}."; pager_abrir "$rs"; return 0
    fi
    [ -x "$ORACLE_HOME/bin/tkprof" ] || { msg="ERRO: $(san "$ORACLE_HOME")/bin/tkprof não encontrado."; return 0; }
    rm -f -- "$tk" "$rs" || { msg="ERRO: não consegui apagar o resumo antigo."; return 0; }
    a=1; b=1; rg=1
  fi
  if [ $a -eq 0 ] || [ $b -eq 0 ]; then msg="ERRO: só um dos 2 arquivos gerados existe; apague com X e gere de novo."; return 0; fi
  [ -x "$ORACLE_HOME/bin/tkprof" ] || { msg="ERRO: $(san "$ORACLE_HOME")/bin/tkprof não encontrado."; return 0; }
  if [ $rg -eq 0 ] && ! confirma "Gerar resumo e tkprof de ${TRC_F##*/} (binds REAIS, modo 600)?"; then msg="Cancelado: nada alterado."; return 0; fi
  msg="Gerando tkprof e resumo (até 60 s cada)..."; HINT_OFF=1; draw; HINT_OFF=0
  # criação atômica (noclobber): falha se alguém criou o arquivo, ou um link, entre a conferência e agora
  if ! ( set -C; : > "$tk" ) 2>/dev/null; then msg="ERRO: não consegui criar ${tk##*/} (já existe?)."; return 0; fi
  if ! ( set -C; : > "$rs" ) 2>/dev/null; then rm -f -- "$tk"; msg="ERRO: não consegui criar ${rs##*/} (já existe?)."; return 0; fi
  out=$("${TMO60[@]}" "$ORACLE_HOME/bin/tkprof" "$TRC_F" "$tk" sys=no sort=exeela </dev/null 2>&1); rc=$?
  if [ $rc -ne 0 ]; then
    rm -f -- "$tk" "$rs"
    if [ $rc -eq 124 ]; then out="excedeu 60 s"; else out=$(printf '%s\n' "$out" | grep -v '^[[:space:]]*$' | tail -1); fi
    msg="ERRO: tkprof falhou (código $rc): $(san "${out:0:80}"); nada gerado."
    return 0
  fi
  LC_ALL=C "${TMO60[@]}" awk "$AWK_RESUMO" "$TRC_F" 2>/dev/null | LC_ALL=C tr -cd '\011\012\040-\176' > "$rs"
  rc=${PIPESTATUS[0]}
  if [ $rc -ne 0 ] || ! chmod 600 "$tk" "$rs" 2>/dev/null; then
    rm -f -- "$tk" "$rs"
    msg="ERRO: falha ao gerar o resumo (código $rc); nada gerado."
    return 0
  fi
  gerados_add "$tk" "$rs"
  msg="OK: resumo gerado: ${rs##*/}."
  pager_abrir "$rs"
  return 0
}

# v1_acao_tkprof (b): abre o _tkprof.txt, se existir.
v1_acao_tkprof() {
  local tk rc
  v1_trc_alvo 0 || return 0
  tk="${TRC_B}_tkprof.txt"
  v1_arq "$tk"; rc=$?
  [ $rc -ne 2 ] || return 0
  if [ $rc -eq 1 ]; then msg="Sem tkprof desta sessão: v gera o resumo e o tkprof."; return 0; fi
  msg="OK: tkprof aberto: ${tk##*/}."
  pager_abrir "$tk"
  return 0
}

# v1_livre <sid> <serial> <tracefile>: 0 = a sessão saiu da V$SESSION e nenhum processo de V$PROCESS usa o .trc
# (PID reaproveitado reusa o nome); 1 = recusado ou consulta falhou (motivo em msg). Tracefile já validado (sem aspas).
v1_livre() {
  local out t s p
  out=$(run_sql "select 'V|' || (select count(*) from v\$session where sid = $1 and serial# = $2) || '|' ||
       (select count(*) from v\$process where tracefile = '$3') from dual;" 2>/dev/null) \
    || { msg="ERRO: não consegui conferir a sessão em V\$SESSION; nada apagado."; return 1; }
  IFS='|' read -r t s p <<< "$(printf '%s\n' "$out" | grep '^V|')"
  s=${s//[[:space:]]/}; p=${p//[[:space:]]/}
  if ! [[ "$s" =~ ^[0-9]+$ && "$p" =~ ^[0-9]+$ ]]; then msg="ERRO: resposta inválida de V\$SESSION; nada apagado."; return 1; fi
  if [ "$s" -gt 0 ]; then msg="RECUSADO: sessão conectada; d desliga e, ao sair, o monitor lista o rm pronto."; return 1; fi
  if [ "$p" -gt 0 ]; then msg="RECUSADO: um processo do Oracle usa este .trc; ele pode estar gravando."; return 1; fi
  return 0
}

# v1_acao_limpar (X): apaga o .trc e os 2 gerados. Só com TRACE=OFF e a sessão já encerrada (v1_livre antes de
# listar e de novo depois do s/N); na prática vale para a linha de uma sessão que saiu depois do último refresh.
v1_acao_limpar() {
  local sid=${sids[selidx]} ser=${sers[selidx]} f0=${tf[selidx]} f l rc achou=0 cnt=0 m
  local -a alvos=()
  [[ "$sid" =~ ^[0-9]+$ && "$ser" =~ ^[0-9]+$ ]] || { msg="ERRO: SID/SERIAL# inválido."; return 0; }
  if [ "${trc[selidx]}" = ON ]; then msg="Trace ligado: desligue antes (d)."; return 0; fi
  v1_trc_alvo 0 || return 0   # antes da consulta: valida também o f0 que entra no SQL
  msg="Conferindo a sessão em V\$SESSION..."; HINT_OFF=1; draw; HINT_OFF=0
  v1_livre "$sid" "$ser" "$f0" || return 0
  alvos=("$TRC_F" "${TRC_B}_tkprof.txt" "${TRC_B}_resumo.txt")
  # valida os 3 alvos antes de qualquer rm (nunca remoção parcial)
  for f in "${alvos[@]}"; do
    v1_arq "$f"; rc=$?
    [ $rc -ne 2 ] || return 0
    [ $rc -ne 0 ] || achou=1
  done
  [ $achou -eq 1 ] || { msg="Nenhum arquivo encontrado para apagar."; return 0; }
  CFL=()
  for f in "${alvos[@]}"; do
    if [ -e "$f" ]; then l=$(san "$(ls -l -- "$f" 2>/dev/null)"); else l="(não existe) $f"; fi
    while [ "${#l}" -gt "$W" ]; do CFL+=("${l:0:W}"); l="  ${l:W}"; done
    CFL+=("$l")
  done
  m=${#CFL[@]}
  if [ "$m" -gt $((rows-6)) ]; then CFL=(); msg="ERRO: a lista não cabe no terminal; aumente a janela. Nada apagado."; return 0; fi
  if ! confirma "Apagar o .trc e os arquivos gerados listados acima?"; then msg="Cancelado: nada alterado."; return 0; fi
  v1_livre "$sid" "$ser" "$f0" || return 0   # a sessão pode ter voltado durante a confirmação
  for f in "${alvos[@]}"; do
    [ -e "$f" ] || continue
    rm -f -- "$f" || { msg="ERRO: falha ao apagar ${f##*/} (apagados antes: $cnt)."; return 0; }
    cnt=$((cnt+1))
  done
  T_KEY=""; tick=1; forcar=1   # o painel recarrega
  msg="OK: $cnt arquivo(s) apagado(s): ${TRC_B##*/}."
  return 0
}

# v1_key <K>: retorna 1 se a tecla não é da view.
v1_key() {
  if pequeno && [ "$1" != IGN ]; then
    msg="terminal pequeno: aumente a janela (mínimo 60x15)"
    return 0
  fi
  case "$1" in
    UP) v1_mover -1 ;;
    DOWN) v1_mover 1 ;;
    PGUP) v1_mover "-$LH" ;;
    PGDN) v1_mover "$LH" ;;
    t)
      if [ "$selidx" -lt 0 ]; then msg="Selecione uma sessão (↑↓) primeiro."
      elif [ "${trc[selidx]}" = ON ]; then msg="Trace já ligado: d desliga."
      else v1_acao_trace; fi ;;
    d)
      if [ "$selidx" -lt 0 ]; then msg="Selecione uma sessão (↑↓) primeiro."
      elif [ "${trc[selidx]}" != ON ]; then msg="Trace desligado: t liga."
      else v1_acao_trace; fi ;;
    v|b|X)
      if [ "$selidx" -lt 0 ]; then msg="Selecione uma sessão (↑↓) primeiro."
      else case "$1" in v) v1_acao_resumo ;; b) v1_acao_tkprof ;; X) v1_acao_limpar ;; esac; fi ;;
    l|x) msg="Use X (maiúsculo) para apagar." ;;
    f) if [ "$modo" = dml ]; then modo=todos; msg="Filtro: todos."; else modo=dml; msg="Filtro: DML."; fi ;;
    o)
      le_linha " Filtro OSUSER (vazio limpa): "
      if [ -z "$ANS" ]; then osf=""; msg="Filtro OSUSER: removido."; need=1; forcar=1
      elif [[ "$ANS" =~ $re_os ]]; then osf=$ANS; msg="Filtro OSUSER: $osf."; need=1; forcar=1
      else msg="ERRO: OSUSER inválido (use letras, dígitos e _ . @ \\ \$ # -, até 30); filtro mantido."; fi ;;
    a)
      if [ "$selidx" -lt 0 ]; then msg="Selecione uma sessão (↑↓) primeiro."
      else msg="tracefile: $(san "${tf[selidx]:-(sem tracefile)}")"; fi ;;
    *) kcomum "$1" || return 1 ;;   # p, r, +, - e u (k_usuario)
  esac
  return 0
}

# v1_help: só o específico da view (a folha de teclas vem de hfolha); 24 linhas no total (o máximo).
v1_help() {
  hsec "Esta view"
  hl "  sqlid e plh: ache o child em V\$SQL; r=linhas; us/ms=tempo do EXEC."
  hl "  {o} filtra por OSUSER (vazio limpa). {f} alterna DML e todos (+SELECT/PL-SQL)."
  hl "  {v} gera (s/N) e abre o resumo do .trc (SQL DML + binds) e o tkprof; se"
  hl "  existem, abre; regera (s/N) se o .trc é mais novo. {b} tkprof. {a} caminho."
  hl "  {X} apaga .trc e gerados só c/ sessão encerrada; senão a saída lista o rm."
  hl "  No less, q volta ao monitor. SPID = processo servidor (*_ora_<SPID>.trc)."
  hl "  '(cursor #N sem texto)': cursor aberto antes do trace; sai após novo parse."
  hl "  Nº à esquerda = ordem de execução; DBMS_OUTPUT da ferramenta oculto."
  hsec "Aviso"
  echo "  Trace com binds grava VALORES REAIS no .trc, no _resumo e no _tkprof (600)."
  echo "  O painel é indicativo (texto do .trc), não prova auditoria. Só captura o"
  echo "  que roda DEPOIS de ligar; reconectar muda o SERIAL# e o trace some."
}

# ---------- estrutura comum das views 2 a 5 (lista com cursor) ----------
# LN[i] = linha crua (campos separados por |); LK[i] = chave estável (o cursor é guardado por ela);
# LFMT = função que formata LN[i] em ROWTXT. Globais próprias (prefixo l/ln): não misturam com as da view 1.
# O texto vindo do banco já chega filtrado (ASCII imprimível, sem | LF CR TAB) por run_sql e translate();
# a validade do valor CRU é calculada no SQL (sqlvalid) e vai como campo: o texto filtrado nunca é usado se a flag for 0.
LN=(); LK=(); ln_n=0; lsel=-1; ltop=0; lkey=""; LPAGE=5; LEMPTY=""; LFMT=""; ROWTXT=""; QOUT=""
CW1=20; CW2=11; CW3=11; QTMO=0; ALT_TMO=0
TRX="'|'||chr(10)||chr(13)||chr(9), '    '"   # 2º e 3º argumentos de translate(): tira | LF CR TAB

# sqlvalid <coluna> <regex>: expressão SQL (1/0) que valida o valor CRU, antes do translate: nulo vale 1;
# não ASCII (asciistr(x) <> x, vale também em charset single-byte), LF e caractere fora da regex valem 0.
# A regex é a mesma do shell; o run_sql fixa nls_sort=binary para os intervalos [A-Z] serem por código.
sqlvalid() {
  printf "case when %s is null then 1 when asciistr(%s) = %s and instr(%s, chr(10)) = 0 and regexp_like(%s, '%s') then 1 else 0 end" \
    "$1" "$1" "$1" "$1" "$1" "$2"
}

lst_reset() { LN=(); LK=(); ln_n=0; lsel=-1; ltop=0; lkey=""; }

# lst_fix [q]: após preencher LN/LK, recoloca o cursor pela chave (sem "q", avisa se o item sumiu).
lst_fix() {
  local j found=-1
  if [ "$ln_n" -eq 0 ]; then lsel=-1; lkey=""; return 0; fi
  if [ -n "$lkey" ]; then
    for ((j = 0; j < ln_n; j++)); do
      if [ "${LK[j]}" = "$lkey" ]; then found=$j; break; fi
    done
    if [ "$found" -lt 0 ] && [ -z "${1:-}" ]; then msg="Item selecionado sumiu; cursor na primeira linha."; fi
  fi
  [ "$found" -ge 0 ] || found=0
  lsel=$found; lkey=${LK[found]}
}

lst_mover() {
  local i
  [ "$ln_n" -gt 0 ] || return 0
  i=$((lsel+$1))
  [ "$i" -ge 0 ] || i=0
  [ "$i" -lt "$ln_n" ] || i=$((ln_n-1))
  lsel=$i; lkey=${LK[i]}
}

# lst_nav <K>: setas e páginas; retorna 1 se a tecla não é de navegação.
lst_nav() {
  case "$1" in
    UP) lst_mover -1 ;;
    DOWN) lst_mover 1 ;;
    PGUP) lst_mover "-$LPAGE" ;;
    PGDN) lst_mover "$LPAGE" ;;
    *) return 1 ;;
  esac
  return 0
}

# kcomum <K>: p pausa, +/- intervalo, r atualiza, u usuário (views 1, 3, 4 e 5; a view 2 trata o u antes);
# retorna 1 se a tecla não é destas.
kcomum() {
  case "$1" in
    p) k_pausa ;;
    u) k_usuario ;;
    '+') k_intervalo 1 ;;
    '-') k_intervalo -1 ;;
    r) k_atualiza ;;
    *) return 1 ;;
  esac
  return 0
}

# split3 <largura>: reparte a largura entre 3 colunas de texto (CW1 mais larga; passa de 26 só em terminal largo).
split3() {
  local e
  CW2=11; CW3=11; CW1=$(($1-22))
  if [ "$CW1" -gt 26 ]; then e=$((CW1-26)); CW2=$((11+e/2)); CW3=$((11+e-e/2)); CW1=26; fi
  [ "$CW1" -ge 8 ] || CW1=8
}

# lst_rows <R>: desenha exatamente R linhas: R-1 da lista (cursor com ">" e reverso) e o indicador de rolagem.
lst_rows() {
  local R=$1 lh j rr s nB
  lh=$((R-1)); [ "$lh" -ge 1 ] || lh=1
  LPAGE=$lh
  if [ "$lsel" -ge 0 ]; then
    [ "$lsel" -ge "$ltop" ] || ltop=$lsel
    [ "$lsel" -lt $((ltop+lh)) ] || ltop=$((lsel-lh+1))
  fi
  [ $((ltop+lh)) -le "$ln_n" ] || ltop=$((ln_n-lh))
  [ "$ltop" -ge 0 ] || ltop=0
  j=$ltop; rr=0
  while [ "$j" -lt "$ln_n" ] && [ "$rr" -lt "$lh" ]; do
    "$LFMT" "${LN[j]}"
    if [ "$j" -eq "$lsel" ]; then emit "> $ROWTXT" 7; else emit "  $ROWTXT"; fi
    j=$((j+1)); rr=$((rr+1))
  done
  if [ "$ln_n" -eq 0 ]; then
    while IFS= read -r s && [ "$rr" -lt "$lh" ]; do emit " $s"; rr=$((rr+1)); done <<< "$LEMPTY"
  fi
  while [ "$rr" -lt "$lh" ]; do emit ""; rr=$((rr+1)); done
  s=""
  [ "$ltop" -eq 0 ] || s="  +$ltop acima"
  nB=$((ln_n-ltop-lh))
  [ "$nB" -le 0 ] || s="$s  +$nB abaixo"
  emit "$s"
}

# err_txt <saída> <rc>: linhas de erro Oracle da saída, com dica de privilégio (texto depende da view).
err_txt() {
  local e dica
  e=$(printf '%s\n' "$1" | grep -E '^(ORA|SP2|PLS)-[0-9]+:|^ERRO:' | head -2 | tr '\n' ' ')
  e=${e//ERRO: /}
  [ -n "$e" ] || e="sqlplus falhou (código $2)"
  if [ "$view" -eq 5 ]; then dica="precisa do role AUDIT_ADMIN/AUDIT_VIEWER ou SYSDBA"
  else dica="sem acesso às views DBA_* / DBMS_MONITOR: use SYSDBA"; fi
  case "$e" in
    *ORA-01031*|*ORA-00942*) printf '%s| %s' "$e" "$dica" ;;
    *PLS-00302*|*PLS-00201*) printf '%s| rotina ou pacote indisponível neste banco' "$e" ;;
    *) printf '%s' "$e" ;;
  esac
}

# q_run <sql> [prefixo]: consulta das views; saída em QOUT. Erro vira aviso (erro) e retorna 1: o chamador mantém
# os dados anteriores. QTMO=1 se o sqlplus estourou os 20 s do run_sql.
q_run() {
  local rc
  QTMO=0
  QOUT=$(run_sql "$1" "${2:-}" 2>&1); rc=$?
  last_ref=$SECONDS
  if [ $rc -ne 0 ] || printf '%s\n' "$QOUT" | grep -qE '^(ORA|SP2)-[0-9]+:|^ERRO:'; then
    # timeout: pausa automática da aba (para de tentar a cada intervalo); só p ou a troca de aba retomam
    case "$QOUT" in *"excedeu 20 s"*) QTMO=1; pausa_auto=1; pausa_mot="consulta lenta" ;; esac
    erro="Falha ao consultar (mantendo dados anteriores): $(err_txt "$QOUT" "$rc")"
    return 1
  fi
  erro=""; pausa_auto=0; pausa_mot=""   # consulta voltou: sai a pausa automática (a do usuário fica)
  return 0
}

# run_alt <sql/plsql>: executa uma alteração; retorna 1 com msg=ERRO se falhar. ALT_TMO=1 se estourou o tempo
# (estado desconhecido: a alteração pode ter sido feita).
run_alt() {
  local out rc
  ALT_TMO=0
  out=$(run_sql "$1" 2>&1); rc=$?
  if [ $rc -ne 0 ] || printf '%s\n' "$out" | grep -qE '^(ORA|SP2)-[0-9]+:'; then
    ! interrompido "$out" "$rc" || ALT_TMO=1   # timeout, cancelamento ou sinal: estado desconhecido
    msg="ERRO: $(err_txt "$out" "$rc")"
    return 1
  fi
  return 0
}

# tmo_note <chave>: após falha de um ENABLE por tempo esgotado, o estado é desconhecido: registra a chave em TRACED.
tmo_note() {
  if [ "$ALT_TMO" -eq 1 ]; then
    traced_add "$1"
    msg="$msg | estado desconhecido: confira nas views 2 ou 5"
  fi
  return 0
}

# ---------- view 2: Traces ativos (DBA_ENABLED_TRACES) ----------
# LN = tipo|primary|q1|q2|waits|binds|instância|sessões|válido; LK = tipo|primary|q1|q2|instância.
# q1/q2 vazios = qualquer (o SQL troca os sentinelas '###ALL_MODULES'/'###ALL_ACTIONS' EXATOS e nulo por vazio).
v2_refresh() {
  local t a b c d e f g h i vp1 vp2 vq1 vq2 vi
  vp1=$(sqlvalid t.primary_id "$re_cid"); vp2=$(sqlvalid t.primary_id "$re_svc")
  vq1=$(sqlvalid t.q1 "$re_mod"); vq2=$(sqlvalid t.q2 "$re_mod"); vi=$(sqlvalid t.instance_name "$re_inst")
  q_run "select linha from (
select 'T|' || t.trace_type || '|' || translate(t.primary_id, $TRX) || '|' ||
       translate(t.q1, $TRX) || '|' || translate(t.q2, $TRX) || '|' ||
       t.waits || '|' || t.binds || '|' || translate(t.instance_name, $TRX) || '|' ||
       case when t.trace_type = 'CLIENT_ID'
            then (select to_char(count(*)) from v\$session s where s.client_identifier = t.primary_id)
            when t.trace_type like 'SERVICE%'
            then (select to_char(count(*)) from v\$session s
                   where s.type = 'USER' and s.service_name = t.primary_id
                     and (t.q1 is null or s.module = t.q1)
                     and (t.q2 is null or s.action = t.q2))
       end || '|' ||
       ((case when t.trace_type = 'CLIENT_ID' then $vp1 else $vp2 end) * ($vq1) * ($vq2) * ($vi)) as linha
  from (select e.*,
               case when e.qualifier_id1 = '###ALL_MODULES' then null else e.qualifier_id1 end q1,
               case when e.qualifier_id2 = '###ALL_ACTIONS' then null else e.qualifier_id2 end q2
          from dba_enabled_traces e) t
 order by t.trace_type, t.primary_id, t.q1, t.q2
) where rownum <= 200;" 'set linesize 2000' || return 0
  LN=(); LK=(); ln_n=0
  while IFS='|' read -r t a b c d e f g h i; do
    [ "$t" = T ] || continue
    LN[ln_n]="$a|$b|$c|$d|$e|$f|$g|$h|$i"; LK[ln_n]="$a|$b|$c|$d|$g"; ln_n=$((ln_n+1))
  done <<< "$QOUT"
  lst_fix
  return 0
}

v2_tick() { :; }

v2_fmt() {
  local tt p q1 q2 w b ins c vok bad=""
  IFS='|' read -r tt p q1 q2 w b ins c vok <<< "$1"
  case "$tt" in SERVICE_MODULE_ACTION) tt=SVC_MOD_ACTION ;; SERVICE_MODULE) tt=SVC_MODULE ;; esac
  case "$tt" in SERVICE|SVC_*) q1=${q1:-*}; q2=${q2:-*} ;; *) q1=-; q2=- ;; esac
  if [ "$w" = TRUE ]; then w=S; else w=N; fi
  if [ "$b" = TRUE ]; then b=S; else b=N; fi
  [ "$vok" = 1 ] || bad="!"
  printf -v ROWTXT '%-14.14s %-*.*s %-*.*s %-*.*s %s %s %-8.8s %4s%s' "$tt" "$CW1" "$CW1" "$p" "$CW2" "$CW2" "$q1" "$CW3" "$CW3" "$q2" "$w" "$b" "$ins" "${c:--}" "$bad"
}

v2_draw() {
  local B=$1 s now pz
  split3 $((W-38))
  printf -v now '%(%H:%M:%S)T' -1
  pz=""; [ $((pausa+pausa_auto)) -eq 0 ] || pz="   [PAUSADO]"
  printf -v s ' Traces ativos (DBA_ENABLED_TRACES)%s   %s   a cada %ss   traces %s' "$pz" "$now" "$seg" "$ln_n"
  emit "$s" 1
  printf -v s '  %-14s %-*s %-*s %-*s %s %s %-8s %4s' TIPO "$CW1" PRIMARY "$CW2" MODULO "$CW3" ACAO W B INST SESS
  emit "$s" 1
  emit " Traces de SESSÃO (view 1) NÃO aparecem aqui; aqui valem p/ sessões FUTURAS." 2
  emit " Cada sessão traçada gera 1 .trc (binds reais se B=S): volume e dado sensível." 2
  emit " SVC_*=serviço/módulo/ação (*=qualquer) W=waits B=binds SESS=sessões !=inválido" 2
  LFMT=v2_fmt
  LEMPTY="nenhum trace de client_id, serviço ou banco ligado. Ligue pelas views 3 e 4."
  lst_rows $((B-5))
}

v2_hint() {
  if [ "$ln_n" -eq 0 ]; then VHINT="ligar pela view 3 ou 4"
  else VHINT="d desliga o selecionado"; fi
}

v2_keys() { VKEYS=" {!d} desliga  {u} usuário   (ligar: views 3 e 4)"; }

# v2_acao_desliga: desliga o trace selecionado com a rotina certa do tipo; confere no mesmo bloco que ele ainda existe.
v2_acao_desliga() {
  local tt p q1 q2 w b ins c vok call key cmd perg chk mq aq alvo iq="NULL"
  [ "$lsel" -ge 0 ] || { msg="Selecione um trace (↑↓) primeiro."; return 0; }
  IFS='|' read -r tt p q1 q2 w b ins c vok <<< "${LN[lsel]}"
  case "$tt" in
    CLIENT_ID|SERVICE|SERVICE_MODULE|SERVICE_MODULE_ACTION) ;;
    *) msg="RECUSADO: tipo $tt; desligue fora do monitor (DATABASE_TRACE_DISABLE)."; return 0 ;;
  esac
  [ "$vok" = 1 ] || { msg="ERRO: valor com caracteres não suportados; não alterado."; return 0; }
  case "$tt" in
    CLIENT_ID)
      # q1, q2 e instância não entram no SQL neste tipo
      [[ "$p" =~ $re_cid ]] || { msg="ERRO: valor com caracteres não suportados; não alterado."; return 0; }
      call="dbms_monitor.client_id_trace_disable(client_id=>'$p')"
      chk="trace_type = 'CLIENT_ID' and primary_id = '$p'"
      key="CID:$p"; cmd="CLIENT_ID_TRACE_DISABLE($p)"; perg="Desligar trace do CLIENT_ID $p?"; alvo="client_id $p" ;;
    *)
      if ! [[ "$p" =~ $re_svc ]] || { [ -n "$q1" ] && ! [[ "$q1" =~ $re_mod ]]; } || { [ -n "$q2" ] && ! [[ "$q2" =~ $re_mod ]]; } \
         || { [ -n "$ins" ] && ! [[ "$ins" =~ $re_inst ]]; }; then
        msg="ERRO: valor com caracteres não suportados; não alterado."; return 0
      fi
      # module_name é obrigatório no DISABLE: sem módulo/ação usa as constantes ALL_MODULES/ALL_ACTIONS
      # (confirmadas só pela doc, não por teste).
      mq="dbms_monitor.all_modules"; [ -z "$q1" ] || mq="'$q1'"
      aq="dbms_monitor.all_actions"; [ -z "$q2" ] || aq="'$q2'"
      [ -z "$ins" ] || iq="'$ins'"
      call="dbms_monitor.serv_mod_act_trace_disable(service_name=>'$p', module_name=>$mq, action_name=>$aq, instance_name=>$iq)"
      chk="trace_type = '$tt' and primary_id = '$p'
     and nvl(decode(qualifier_id1, '###ALL_MODULES', null, qualifier_id1), '~') = nvl('$q1', '~')
     and nvl(decode(qualifier_id2, '###ALL_ACTIONS', null, qualifier_id2), '~') = nvl('$q2', '~')
     and nvl(instance_name, '~') = nvl('$ins', '~')"
      key="SVC:$p|${q1:-*}|${q2:-*}"; cmd="SERV_MOD_ACT_TRACE_DISABLE($p, ${q1:-qualquer módulo}, ${q2:-qualquer ação})"
      perg="Desligar trace $tt: $p/${q1:-*}/${q2:-*}?"; alvo="serviço $p/${q1:-*}/${q2:-*}" ;;
  esac
  if ! confirma "$perg"; then msg="Cancelado: nada alterado."; return 0; fi
  msg="Executando $cmd..."
  HINT_OFF=1; draw; HINT_OFF=0
  run_alt "declare
  n number;
begin
  select count(*) into n from dba_enabled_traces
   where $chk;
  if n = 0 then raise_application_error(-20001, 'trace nao existe mais ou mudou; atualize a lista (r)'); end if;
  $call;
end;
/" || return 0
  # o monitor sempre liga com instance NULL: linha com instância não é a que ele registrou
  case "$key" in SVC:*) [ -n "$ins" ] || traced_del "$key" ;; *) traced_del "$key" ;; esac
  v2_refresh; forcar=1
  if [ -n "$erro" ]; then msg="OK: trace desligado em $alvo; estado não confirmado."
  else msg="OK: trace desligado em $alvo; restam $ln_n."; fi
  return 0
}

v2_key() {
  if pequeno && [ "$1" != IGN ]; then msg="terminal pequeno: aumente a janela (mínimo 60x15)"; return 0; fi
  lst_nav "$1" && return 0
  case "$1" in
    u) msg="A view 2 lista o banco inteiro; u vale nas views 1, 3, 4 e 5." ;;
    d) v2_acao_desliga ;;
    t|n) msg="Ligar trace: views 3 e 4 (t liga, n digita)." ;;
    *) kcomum "$1" || return 1 ;;
  esac
  return 0
}

v2_help() {
  hsec "Esta view"
  hl "  Traces por client_id, serviço/módulo/ação e banco (DBA_ENABLED_TRACES)."
  hl "  Traces de SESSÃO (view 1) NÃO aparecem aqui; estes valem p/ sessões FUTURAS."
  hl "  SESS = sessões afetadas hoje. SVC_* = serviço/módulo/ação, * = qualquer."
  hl "  W=waits, B=binds (S/N). '!' = caractere não suportado: não desliga."
  hl "  {d} desliga o selecionado (s/N) e confere que ele ainda existe:"
  hl "  CLIENT_ID_TRACE_DISABLE ou SERV_MOD_ACT_TRACE_DISABLE (valores da linha)."
  hl "  DATABASE/INSTANCE: fora do monitor (DBMS_MONITOR.DATABASE_TRACE_DISABLE)."
  hsec "Aviso"
  echo "  Trace com binds grava VALORES REAIS nos .trc; desligar não apaga os .trc"
  echo "  (a view 1 apaga, com X). Cada sessão traçada gera 1 .trc."
}

# ---------- view 3: Serviço/Módulo/Ação (trace de sessões futuras) ----------
# LN = serviço|módulo|ação|sessões|válido|program; LK = serviço|módulo|ação. Vazio = qualquer.
v3_refresh() {
  local t a b c d e f vs vm va
  vs=$(sqlvalid s.service_name "$re_svc"); vm=$(sqlvalid s.module "$re_mod"); va=$(sqlvalid s.action "$re_mod")
  q_run "select linha from (
select 'S|' || translate(s.service_name, $TRX) || '|' || translate(s.module, $TRX) || '|' ||
       translate(s.action, $TRX) || '|' || count(*) || '|' || (($vs) * ($vm) * ($va)) || '|' ||
       substr(translate(min(s.program), $TRX), 1, 40) as linha
  from v\$session s
 where s.username = '$u'
 group by s.service_name, s.module, s.action
 order by s.service_name, s.module, s.action
) where rownum <= 200;" 'set linesize 1000' || return 0
  LN=(); LK=(); ln_n=0
  while IFS='|' read -r t a b c d e f; do
    [ "$t" = S ] || continue
    LN[ln_n]="$a|$b|$c|$d|$e|$f"; LK[ln_n]="$a|$b|$c"; ln_n=$((ln_n+1))
  done <<< "$QOUT"
  lst_fix
  return 0
}

v3_tick() { :; }

v3_fmt() {
  local svc mod act cnt vok prg bad=" "
  IFS='|' read -r svc mod act cnt vok prg <<< "$1"
  if [ "$vok" != 1 ] || ! [[ "$svc" =~ $re_svc ]] || { [ -n "$mod" ] && ! [[ "$mod" =~ $re_mod ]]; } || { [ -n "$act" ] && ! [[ "$act" =~ $re_mod ]]; }; then bad="!"; fi
  printf -v ROWTXT '%-*.*s %-*.*s %-*.*s %4s %s%.13s' "$CW1" "$CW1" "$svc" "$CW2" "$CW2" "${mod:--}" "$CW3" "$CW3" "${act:--}" "$cnt" "$bad" "$prg"
}

v3_draw() {
  local B=$1 s now pz
  split3 $((W-24))
  printf -v now '%(%H:%M:%S)T' -1
  pz=""; [ $((pausa+pausa_auto)) -eq 0 ] || pz="   [PAUSADO]"
  printf -v s ' Serviço/Módulo/Ação%s   usuário %s   %s   a cada %ss   combinações %s' "$pz" "$u" "$now" "$seg" "$ln_n"
  emit "$s" 1
  printf -v s '  %-*s %-*s %-*s %4s %s' "$CW1" SERVICE "$CW2" MODULE "$CW3" ACTION SESS ' PROGRAM'
  emit "$s" 1
  emit " Sessões novas; nas já conectadas a doc não especifica: confira na view 1/2." 2
  emit " Risco: pode afetar MUITAS sessões; cada uma gera 1 .trc com binds reais." 2
  emit " Pede CONFIRMA; desliga na view 2 (d). '-' = vazio (qualquer). '!' = inválido." 2
  LFMT=v3_fmt
  LEMPTY="nenhuma sessão de $u no momento. Tecle n para digitar serviço/módulo/ação."
  lst_rows $((B-5))
}

v3_hint() { VHINT="t liga o selecionado; n digita outro"; }

v3_keys() { VKEYS=" {!t} liga  {n} digita  {u} usuário   (desligar: view 2)"; }

# v3_ligar <serviço> <módulo> <ação> <válido>: valida, mostra o alcance (sessões do BANCO que casam hoje) e liga.
# Exige CONFIRMA; com mais de 20 sessões, o nome exato do serviço. Serviço de sistema/padrão inteiro: recusado.
v3_ligar() {
  local svc=$1 mod=$2 act=$3 vok=$4 cnt="" cond out t a dn sl padrao=0 mq="" aq="" key cmd word perg l
  local -a dl=() L=()
  # '###ALL_MODULES'/'###ALL_ACTIONS' (e qualquer valor com "#" no início) são reservados: o DBMS_MONITOR os trata como "todos"
  if [[ "$svc" == '#'* || "$mod" == '#'* || "$act" == '#'* ]]; then
    msg="RECUSADO: valor reservado (começa com #); nada alterado."; return 0
  fi
  if [ "$vok" != 1 ] || ! [[ "$svc" =~ $re_svc ]] || { [ -n "$mod" ] && ! [[ "$mod" =~ $re_mod ]]; } || { [ -n "$act" ] && ! [[ "$act" =~ $re_mod ]]; }; then
    msg="ERRO: valor com caracteres não suportados (sem aspas, & ou |; serviço até 64, módulo/ação até 48); nada alterado."
    return 0
  fi
  if [ -z "$mod" ] && [ -n "$act" ]; then
    msg="ERRO: ação sem módulo não é suportada pelo monitor; informe o módulo. Nada alterado."; return 0
  fi
  # SYS$BACKGROUND: sempre recusado; os demais SYS$* (SYS$USERS...) e o serviço padrão: só no serviço inteiro
  if [ "${svc^^}" = 'SYS$BACKGROUND' ]; then
    msg="RECUSADO: SYS\$BACKGROUND (processos de fundo); nada alterado."; return 0
  fi
  if [ -z "$mod" ]; then
    case "${svc^^}" in
      'SYS$'*) msg="RECUSADO: serviço $svc inteiro; nada alterado."; return 0 ;;
    esac
  fi
  cond="service_name = '$svc'"
  [ -z "$mod" ] || cond="$cond and module = '$mod'"
  [ -z "$act" ] || cond="$cond and action = '$act'"
  # contagem do banco inteiro (todos os tipos de sessão) e nomes do serviço padrão (db_unique_name, service_names)
  out=$(run_sql "select 'N|' || count(*) from v\$session where $cond;
select 'D|' || lower(value) from v\$parameter where name in ('db_unique_name', 'service_names');" 2>/dev/null) \
    || { msg="ERRO: não consegui contar as sessões afetadas nem ler o serviço padrão; nada alterado."; return 0; }
  while IFS='|' read -r t a; do
    case "$t" in
      N) cnt=${a//[[:space:]]/} ;;
      D) IFS=',' read -ra dl <<< "$a"
         sl=${svc,,}
         for dn in "${dl[@]}"; do
           dn=${dn//[[:space:]]/}
           [ -n "$dn" ] || continue
           if [ "$sl" = "$dn" ] || [ "${sl%%.*}" = "${dn%%.*}" ]; then padrao=1; fi
         done ;;
    esac
  done <<< "$out"
  [[ "$cnt" =~ ^[0-9]+$ ]] || { msg="ERRO: contagem de sessões inválida; nada alterado."; return 0; }
  if [ -z "$mod" ] && [ "$padrao" -eq 1 ]; then
    msg="RECUSADO: serviço padrão $svc inteiro; nada alterado."; return 0
  fi
  [ -z "$mod" ] || mq=", module_name=>'$mod'"
  [ -z "$act" ] || aq=", action_name=>'$act'"
  key="SVC:$svc|${mod:-*}|${act:-*}"   # "|" não passa em nenhuma regex: a chave não é ambígua
  cmd="SERV_MOD_ACT_TRACE_ENABLE($svc, ${mod:-qualquer módulo}, ${act:-qualquer ação}, waits=>TRUE, binds=>TRUE)"
  if [ -z "$mod" ]; then L+=("ATENÇÃO: hoje $cnt sessões casam: SERVIÇO INTEIRO, .trc com binds reais.")
  else L+=("ATENÇÃO: hoje $cnt sessões casam: cada uma gera 1 .trc com binds reais."); fi
  L+=("Serviço: $svc")
  l="Módulo: ${mod:-qualquer}   Ação: ${act:-qualquer}"
  if [ "${#l}" -le 79 ]; then L+=("$l"); else L+=("Módulo: ${mod:-qualquer}" "Ação: ${act:-qualquer}"); fi
  L+=("Comando: DBMS_MONITOR.SERV_MOD_ACT_TRACE_ENABLE, waits e binds TRUE" "Desligar: view 2, tecla d.")
  if [ "$cnt" -gt 20 ]; then
    word=$svc; perg="Mais de 20 sessões: digite o nome EXATO do serviço (acima): "
  else
    word=CONFIRMA; perg="Digite CONFIRMA para ligar o trace: "
  fi
  confirma_forte "$word" "$perg" "${L[@]}" || { cf_cancel; return 0; }
  msg="Executando SERV_MOD_ACT_TRACE_ENABLE em $svc/${mod:-*}/${act:-*}..."
  HINT_OFF=1; draw; HINT_OFF=0
  sinais_off   # Ctrl+C não sai entre ligar e registrar em TRACED
  run_alt "declare
  n number;
begin
  select count(*) into n from dba_enabled_traces
   where trace_type like 'SERVICE%' and primary_id = '$svc'
     and nvl(decode(qualifier_id1, '###ALL_MODULES', null, qualifier_id1), '~') = nvl('$mod', '~')
     and nvl(decode(qualifier_id2, '###ALL_ACTIONS', null, qualifier_id2), '~') = nvl('$act', '~');
  if n > 0 then raise_application_error(-20001, 'ja existe trace ligado para este servico/modulo/acao (view 2)'); end if;
  dbms_monitor.serv_mod_act_trace_enable(service_name=>'$svc'$mq$aq, waits=>TRUE, binds=>TRUE, instance_name=>NULL);
end;
/" || { tmo_note "$key"; sinais_on; return 0; }
  traced_add "$key"
  sinais_on
  msg="OK: trace ligado em serviço $svc/${mod:-*}/${act:-*}; $cnt sessões casam."
  return 0
}

v3_key() {
  local svc mod act cnt vok prg
  if pequeno && [ "$1" != IGN ]; then msg="terminal pequeno: aumente a janela (mínimo 60x15)"; return 0; fi
  lst_nav "$1" && return 0
  case "$1" in
    t)
      if [ "$lsel" -lt 0 ]; then msg="Selecione uma combinação (↑↓) primeiro."
      else IFS='|' read -r svc mod act cnt vok prg <<< "${LN[lsel]}"; v3_ligar "$svc" "$mod" "$act" "$vok"; fi ;;
    n)
      le_linha " Serviço (vazio cancela): "; svc=$ANS
      if [ -z "$svc" ]; then msg="Cancelado: nada alterado."; return 0; fi
      le_linha " Módulo (vazio = qualquer): "; mod=$ANS
      le_linha " Ação (vazio = qualquer): "; act=$ANS
      v3_ligar "$svc" "$mod" "$act" 1 ;;
    d) msg="Desligar trace: view 2 (d)." ;;
    *) kcomum "$1" || return 1 ;;
  esac
  return 0
}

v3_help() {
  hsec "Esta view"
  hl "  Sessões de $u por serviço/módulo/ação e contagem."
  hl "  {t} liga a selecionada; {n} digita (módulo/ação vazios = qualquer; ação sem"
  hl "  módulo não é aceita). Valor que começa com # é reservado: recusado."
  hl "  Vale p/ sessões NOVAS; nas já conectadas a doc não diz: veja as views 1/2."
  hl "  RECUSA: SYS\$BACKGROUND sempre; SYS\$* e o serviço padrão inteiro."
  hl "  Mostra as sessões do banco que casam; CONFIRMA (mais de 20: o serviço)."
  hl "  Desligar: view 2 ({d}). '!' na linha = valor com caracteres não suportados."
  hsec "Aviso"
  echo "  Pode afetar MUITAS sessões: cada uma gera 1 .trc com binds reais (sensível)."
  echo "  Ao sair, o monitor desliga os traces que ligou (exceto policy de audit)."
}

# ---------- view 4: Client ID ----------
# LN = client_id|sessões|válido|program; LK = client_id.
v4_refresh() {
  local t a b c d vc
  vc=$(sqlvalid s.client_identifier "$re_cid")
  q_run "select linha from (
select 'C|' || translate(s.client_identifier, $TRX) || '|' || count(*) || '|' || ($vc) || '|' ||
       substr(translate(min(s.program), $TRX), 1, 40) as linha
  from v\$session s
 where s.username = '$u' and s.client_identifier is not null
 group by s.client_identifier
 order by s.client_identifier
) where rownum <= 200;" 'set linesize 1000' || return 0
  LN=(); LK=(); ln_n=0
  while IFS='|' read -r t a b c d; do
    [ "$t" = C ] || continue
    LN[ln_n]="$a|$b|$c|$d"; LK[ln_n]=$a; ln_n=$((ln_n+1))
  done <<< "$QOUT"
  lst_fix
  return 0
}

v4_tick() { :; }

v4_fmt() {
  local cid cnt vok prg bad=" "
  IFS='|' read -r cid cnt vok prg <<< "$1"
  if [ "$vok" != 1 ] || ! [[ "$cid" =~ $re_cid ]]; then bad="!"; fi
  printf -v ROWTXT '%-40.40s %4s %s%.30s' "$cid" "$cnt" "$bad" "$prg"
}

v4_draw() {
  local B=$1 s now pz
  printf -v now '%(%H:%M:%S)T' -1
  pz=""; [ $((pausa+pausa_auto)) -eq 0 ] || pz="   [PAUSADO]"
  printf -v s ' Client ID%s   usuário %s   %s   a cada %ss   client_ids %s' "$pz" "$u" "$now" "$seg" "$ln_n"
  emit "$s" 1
  printf -v s '  %-40s %4s %s' CLIENT_ID SESS ' PROGRAM'
  emit "$s" 1
  emit " Sessões novas; nas já conectadas a doc não especifica: confira na view 1/2." 2
  emit " Cada sessão traçada gera 1 .trc com binds reais. Desligar: view 2 (d)." 2
  emit " A aplicação define o id com DBMS_SESSION.SET_IDENTIFIER. '!' = inválido." 2
  LFMT=v4_fmt
  LEMPTY="nenhuma sessão de $u com CLIENT_IDENTIFIER. A aplicação precisa definir
DBMS_SESSION.SET_IDENTIFIER (ou o client identifier do OCI); sem isso use a view 3."
  lst_rows $((B-5))
}

v4_hint() { VHINT="t liga o selecionado; n digita outro"; }

v4_keys() { VKEYS=" {!t} liga  {n} digita  {u} usuário   (desligar: view 2)"; }

# v4_ligar <client_id> <válido>: conta as sessões do BANCO com esse id e liga com CONFIRMA
# (mais de 20 sessões: exige digitar o client_id).
v4_ligar() {
  local cid=$1 vok=$2 cnt out word perg
  local -a L=()
  if [ "$vok" != 1 ] || ! [[ "$cid" =~ $re_cid ]]; then
    msg="ERRO: valor com caracteres não suportados (use A-Z a-z 0-9 _ . @ : -, até 64); nada alterado."; return 0
  fi
  cnt=$(run_sql "select count(*) from v\$session where client_identifier = '$cid';" 2>/dev/null) \
    || { msg="ERRO: não consegui contar as sessões afetadas; nada alterado."; return 0; }
  cnt=${cnt//[[:space:]]/}
  [[ "$cnt" =~ ^[0-9]+$ ]] || { msg="ERRO: contagem de sessões inválida; nada alterado."; return 0; }
  L=("ATENÇÃO: hoje $cnt sessões casam: cada uma gera 1 .trc com binds reais."
     "CLIENT_ID: $cid"
     "Comando: DBMS_MONITOR.CLIENT_ID_TRACE_ENABLE, waits e binds TRUE"
     "Desligar: view 2, tecla d.")
  if [ "$cnt" -gt 20 ]; then
    word=$cid; perg="Mais de 20 sessões: digite o client_id EXATO (acima): "
  else
    word=CONFIRMA; perg="Digite CONFIRMA para ligar o trace: "
  fi
  confirma_forte "$word" "$perg" "${L[@]}" || { cf_cancel; return 0; }
  msg="Executando CLIENT_ID_TRACE_ENABLE em $cid..."
  HINT_OFF=1; draw; HINT_OFF=0
  sinais_off   # Ctrl+C não sai entre ligar e registrar em TRACED
  run_alt "declare
  n number;
begin
  select count(*) into n from dba_enabled_traces where trace_type = 'CLIENT_ID' and primary_id = '$cid';
  if n > 0 then raise_application_error(-20001, 'ja existe trace ligado para este client_id (view 2)'); end if;
  dbms_monitor.client_id_trace_enable(client_id=>'$cid', waits=>TRUE, binds=>TRUE);
end;
/" || { tmo_note "CID:$cid"; sinais_on; return 0; }
  traced_add "CID:$cid"
  sinais_on
  msg="OK: trace ligado em client_id $cid; $cnt sessões casam."
  return 0
}

v4_key() {
  local cid cnt vok prg
  if pequeno && [ "$1" != IGN ]; then msg="terminal pequeno: aumente a janela (mínimo 60x15)"; return 0; fi
  lst_nav "$1" && return 0
  case "$1" in
    t)
      if [ "$lsel" -lt 0 ]; then msg="Selecione um client_id (↑↓) primeiro."
      else IFS='|' read -r cid cnt vok prg <<< "${LN[lsel]}"; v4_ligar "$cid" "$vok"; fi ;;
    n)
      le_linha " CLIENT_ID (vazio cancela): "
      if [ -z "$ANS" ]; then msg="Cancelado: nada alterado."; else v4_ligar "$ANS" 1; fi ;;
    d) msg="Desligar trace: view 2 (d)." ;;
    *) kcomum "$1" || return 1 ;;
  esac
  return 0
}

v4_help() {
  hsec "Esta view"
  hl "  Client IDs das sessões de $u, com contagem."
  hl "  {t} liga o client_id selecionado; {n} digita um client_id."
  hl "  Mostra quantas sessões do banco têm esse id; pede CONFIRMA (mais de 20: o"
  hl "  client_id exato). A doc não especifica o efeito em sessões já conectadas."
  hl "  Sem client_id: a aplicação precisa definir DBMS_SESSION.SET_IDENTIFIER (ou o"
  hl "  client identifier do OCI); sem isso use a view 3. Desligar: view 2 ({d})."
  hsec "Aviso"
  echo "  Cada sessão traçada gera 1 .trc com binds reais (dado sensível)."
  echo "  Ao sair, o monitor desliga os traces que ligou (exceto policy de audit)."
}

# ---------- view 5: Unified Audit (auditoria por policy, sem arquivo .trc) ----------
# m5: A = eventos (UNIFIED_AUDIT_TRAIL), B = policies; f5: dml | todas (só no modo A).
# Modo A: LN = hora|ação|schema.objeto|return_code|sql_text|sql_binds; LK = a própria linha + "#" + nº de ocorrência
# (única e estável entre refreshes). A consulta de policies só roda no modo B.
# Modo B: LN = policy|opções|hab|success|failure; LK = policy. PSTAT guarda o estado da policy do monitor.
# Intervalo mínimo da view: 30 s (UNIFIED_AUDIT_TRAIL é lenta); timeout (20 s) pausa a view.
m5=A; f5=dml; PSTAT="(m consulta as policies)"

# POLCHK: trecho PL/SQL (usa v_pol e n) que exige que a policy EXISTENTE seja a do monitor: exatamente as opções
# INSERT, UPDATE, DELETE, global (sem ON objeto) e sem WHEN. Falhou: ORA-20001 e nada é alterado.
# Objeto e condição nulos ou 'NONE' valem como ausentes. Não checa audit_option_type (evita falso bloqueio).
POLCHK="  select count(*) into n from audit_unified_policies where policy_name = v_pol
     and (audit_option not in ('INSERT', 'UPDATE', 'DELETE') or nvl(object_name, 'NONE') <> 'NONE'
          or nvl(audit_condition, 'NONE') <> 'NONE');
  if n > 0 then raise_application_error(-20001, 'policy nao e a do monitor (acoes, objeto ou WHEN diferentes); nada alterado'); end if;
  select count(distinct audit_option) into n from audit_unified_policies where policy_name = v_pol;
  if n <> 3 then raise_application_error(-20001, 'policy nao tem exatamente INSERT, UPDATE, DELETE; nada alterado'); end if;"

v5_refresh() {
  local cond="" t a b c d e f atend=0 first=0 pol="MONITOR_DML_$u" j k occ
  if [ "$m5" = A ]; then
    [ "$lsel" -ne $((ln_n-1)) ] || atend=1   # cursor no fim: segue os eventos novos
    [ -n "$lkey" ] || first=1
    [ "$f5" != dml ] || cond="and action_name in ('INSERT','UPDATE','DELETE')"
    q_run "select linha from (select linha, ts from (
select 'E|' || to_char(event_timestamp, 'HH24:MI:SS') || '|' || action_name || '|' ||
       translate(substr(object_schema || '.' || object_name, 1, 80), $TRX) || '|' || return_code || '|' ||
       translate(dbms_lob.substr(sql_text, 500, 1), $TRX) || '|' ||
       translate(dbms_lob.substr(sql_binds, 300, 1), $TRX) as linha, event_timestamp as ts
  from unified_audit_trail
 where dbusername = '$u' and event_timestamp >= localtimestamp - interval '10' minute $cond
 order by event_timestamp desc
) where rownum <= 100) order by ts;" 'set linesize 2000' || return 0   # timeout: q_run pausa a aba
    LN=(); LK=(); ln_n=0
    while IFS='|' read -r t a b c d e f; do
      [ "$t" = E ] || continue
      k="$a|$b|$c|$d|$e|$f"
      occ=1   # nº da ocorrência da mesma linha (a chave fica única e estável entre refreshes)
      for ((j = 0; j < ln_n; j++)); do
        if [ "${LN[j]}" = "$k" ]; then occ=$((occ+1)); fi
      done
      LN[ln_n]=$k; LK[ln_n]="$k#$occ"; ln_n=$((ln_n+1))
    done <<< "$QOUT"
    lst_fix q
    if [ "$ln_n" -gt 0 ] && { [ "$atend" -eq 1 ] || [ "$first" -eq 1 ]; }; then lsel=$((ln_n-1)); lkey=${LK[lsel]}; fi
  else
    q_run "select 'P|' || translate(p.policy_name, $TRX) || '|' || p.nopt || '|' ||
       decode(e.rk, 5, 'EXCETO', 4, 'USUARIO', 3, 'TODOS', 2, 'OUTROS', 'NAO') || '|' ||
       nvl(e.suc, '-') || '|' || nvl(e.fal, '-')
  from (select policy_name, count(*) nopt from audit_unified_policies group by policy_name) p
  left join (select policy_name,
                    max(case when enabled_option = 'EXCEPT USER' and entity_name = '$u' then 5
                             when enabled_option = 'BY USER' and entity_name = '$u' then 4
                             when entity_name = 'ALL USERS' then 3
                             else 2 end) rk,
                    max(case when entity_name in ('$u', 'ALL USERS') then success end) suc,
                    max(case when entity_name in ('$u', 'ALL USERS') then failure end) fal
               from audit_unified_enabled_policies
              group by policy_name) e
    on e.policy_name = p.policy_name
 order by p.policy_name;" 'set linesize 1000' || return 0   # timeout: q_run pausa a aba
    LN=(); LK=(); ln_n=0
    PSTAT="não existe (c cria, no modo policies)"
    while IFS='|' read -r t a b c d e; do
      [ "$t" = P ] || continue
      LN[ln_n]="$a|$b|$c|$d|$e"; LK[ln_n]=$a; ln_n=$((ln_n+1))
      if [ "$a" = "$pol" ]; then
        case "$c" in
          USUARIO) PSTAT="HABILITADA p/ o usuário (success $d, failure $e)" ;;
          EXCETO) PSTAT="existe com EXCEPT (não audita este usuário)" ;;
          TODOS) PSTAT="existe, habilitada para TODOS os usuários" ;;
          OUTROS) PSTAT="existe, habilitada só p/ outras entidades" ;;
          *) PSTAT="existe, NÃO habilitada p/ o usuário" ;;
        esac
      fi
    done <<< "$QOUT"
    lst_fix
  fi
  return 0
}

v5_tick() { :; }

v5_fmte() {
  local h a o rc s b
  IFS='|' read -r h a o rc s b <<< "$1"
  o=${o#.}; o=${o%.}
  printf -v ROWTXT '%-8s %-7.7s %-5.5s %-24.24s %s%s' "$h" "$a" "$rc" "$o" "$s" "${b:+ [$b]}"
}

# colunas (em 80): 30+1+3+1+7+1+7+1+7+1+7 = 66, mais 2 do cursor.
v5_fmtp() {
  local nm no hb su fa acc=LEITURA
  IFS='|' read -r nm no hb su fa <<< "$1"
  [ "$nm" != "MONITOR_DML_$u" ] || acc=ALTERA
  printf -v ROWTXT '%-30.30s %3.3s %-7.7s %-7.7s %-7.7s %s' "$nm" "$no" "$hb" "$su" "$fa" "$acc"
}

v5_draw() {
  local B=$1 s now pz md ef=$seg
  [ "$ef" -ge 30 ] || ef=30
  printf -v now '%(%H:%M:%S)T' -1
  pz=""; [ $((pausa+pausa_auto)) -eq 0 ] || pz="   [PAUSADO]"
  if [ "$m5" = A ]; then
    if [ "$f5" = dml ]; then md="DML 10min"; else md="TODAS 10min"; fi
  else md="POLICIES"; fi
  printf -v s ' Unified Audit%s  %s  %s  %s  %ss' "$pz" "$u" "$md" "$now" "$ef"
  emit "$s" 1
  emit " policy do monitor (MONITOR_DML_<usuário>): $PSTAT"
  if [ "$m5" = A ]; then
    printf -v s '  %-8s %-7s %-5s %-24s %s' HORA ACAO RC OBJETO 'SQL [BINDS]'
    emit "$s" 1
    emit " Gravação imediata em 19c; auditoria não mostra SELECT nem plano/tempo." 2
    emit " MERGE aparece como INSERT/UPDATE/DELETE. Só audita sessões iniciadas depois." 2
    if [ "$seg" -lt 30 ]; then emit " Intervalo mínimo de 30 s nesta view (consulta lenta); p pausa." 2
    else emit " Consulta lenta pausa a view (p retoma). Evite intervalos curtos." 2; fi
    LFMT=v5_fmte
    LEMPTY="nenhum evento em 10 min. Há policy habilitada (m)? A sessão é nova?"
  else
    printf -v s '  %-30s %3s %-7s %-7s %-7s %s' POLICY OPC HAB SUCCESS FAILURE ACESSO
    emit "$s" 1
    emit " HAB: USUARIO=BY USER; EXCETO=EXCEPT USER; TODOS=ALL USERS; OUTROS; NAO." 2
    emit " Só a MONITOR_DML_<usuário> é ALTERA (c cria, X remove); as demais LEITURA." 2
    emit " AUDIT/NOAUDIT só valem p/ sessões NOVAS. AUDSYS cresce (DBMS_AUDIT_MGMT)." 2
    LFMT=v5_fmtp
    LEMPTY="nenhuma policy de auditoria unificada encontrada."
  fi
  lst_rows $((B-6))
}

v5_hint() {
  if [ "$m5" = A ]; then VHINT="m policies; f DML/todas"
  else VHINT="c cria MONITOR_DML_$u; X remove; m eventos"; fi
}

v5_keys() {
  if [ "$m5" = A ]; then VKEYS=" {m} policies  {f} DML/todas  {u} usuário"
  else VKEYS=" {m} eventos  {!c} cria  {!X} remove  {u} usuário"; fi
}

# v5_criar: cria (se não existir) e habilita MONITOR_DML_<USUARIO>; exige CONFIRMA e mostra os comandos.
# Dois blocos: se o CREATE passar e o AUDIT falhar, a policy fica registrada em TRACED (estado incerto).
# As ações abaixo (INSERT, UPDATE, DELETE) devem coincidir com POL_ACTIONS.
v5_criar() {
  local pol="MONITOR_DML_$u" decl
  if ! [[ "$pol" =~ $re_pol ]]; then msg="ERRO: nome de policy inválido para o usuário $u (usuário até 30 caracteres); nada alterado."; return 0; fi
  confirma_forte CONFIRMA "Digite CONFIRMA para criar e habilitar a policy: " \
    "1) CREATE AUDIT POLICY $pol" \
    "   ACTIONS $POL_ACTIONS" \
    "2) AUDIT POLICY $pol" \
    "   BY $u" \
    "ATENÇÃO: audita TODO DML de $u em qualquer tabela." \
    "Grava SQL e BINDS reais (dado pessoal) no AUDSYS, legível por AUDIT_VIEWER;" \
    "persiste depois que o monitor sair. Só audita sessões iniciadas DEPOIS." \
    "Desfazer: m, selecionar a policy, X." || { cf_cancel; return 0; }
  decl="declare
  v_pol constant varchar2(128) := dbms_assert.simple_sql_name('$pol');
  v_usr constant varchar2(128) := dbms_assert.simple_sql_name('$u');
  n number;
begin
  if v_pol <> 'MONITOR_DML_' || v_usr then raise_application_error(-20001, 'policy diferente de MONITOR_DML_<usuario>'); end if;"
  msg="Executando CREATE AUDIT POLICY $pol..."
  HINT_OFF=1; draw; HINT_OFF=0
  run_alt "$decl
  select count(*) into n from audit_unified_policies where policy_name = v_pol;
  if n = 0 then
    execute immediate 'CREATE AUDIT POLICY ' || v_pol || ' ACTIONS $POL_ACTIONS';
  else
$POLCHK
  end if;
end;
/" || { tmo_note "POL:$pol"; return 0; }
  msg="Executando AUDIT POLICY $pol BY $u..."
  HINT_OFF=1; draw; HINT_OFF=0
  run_alt "$decl
  select count(*) into n from audit_unified_policies where policy_name = v_pol;
  if n = 0 then raise_application_error(-20001, 'policy nao existe'); end if;
$POLCHK
  select count(*) into n from audit_unified_enabled_policies where policy_name = v_pol and entity_name = v_usr;
  if n > 0 then raise_application_error(-20001, 'policy ja tem habilitacao (BY/EXCEPT) para este usuario; use X (modo policies)'); end if;
  execute immediate 'AUDIT POLICY ' || v_pol || ' BY ' || v_usr;
end;
/" || {
    traced_add "POL:$pol"
    msg="$msg | policy criada, mas a habilitação falhou ou já existia: confira no modo policies (m)"
    tmo_note "POL:$pol"
    return 0
  }
  traced_add "POL:$pol"
  v5_refresh; forcar=1
  msg="OK: policy $pol criada e habilitada."
  return 0
}

# v5_remover: NOAUDIT + DROP só da policy MONITOR_DML_<usuário monitorado> (nome exato); exige CONFIRMA.
v5_remover() {
  local pol
  [ "$lsel" -ge 0 ] || { msg="Selecione uma policy (↑↓) primeiro."; return 0; }
  pol=${LK[lsel]}
  if [ "$pol" != "MONITOR_DML_$u" ] || ! [[ "$pol" =~ $re_pol ]]; then
    msg="RECUSADO: policy $(san "$pol") é LEITURA; só remove MONITOR_DML_$u."; return 0
  fi
  confirma_forte CONFIRMA "Digite CONFIRMA para remover a policy: " \
    "1) NOAUDIT POLICY $pol" \
    "   BY $u" \
    "2) DROP AUDIT POLICY $pol" \
    "ATENÇÃO: o DROP falha se a policy estiver habilitada para outra entidade." \
    "Eventos já gravados permanecem no AUDSYS (limpeza: DBMS_AUDIT_MGMT)." || { cf_cancel; return 0; }
  msg="Executando NOAUDIT POLICY / DROP AUDIT POLICY $pol..."
  HINT_OFF=1; draw; HINT_OFF=0
  run_alt "declare
  v_pol constant varchar2(128) := dbms_assert.simple_sql_name('$pol');
  v_usr constant varchar2(128) := dbms_assert.simple_sql_name('$u');
  n number;
begin
  if v_pol <> 'MONITOR_DML_' || v_usr then raise_application_error(-20001, 'so MONITOR_DML_<usuario> pode ser removida pelo monitor'); end if;
  select count(*) into n from audit_unified_policies where policy_name = v_pol;
  if n = 0 then raise_application_error(-20001, 'policy nao existe mais; atualize a lista (r)'); end if;
  select count(*) into n from audit_unified_enabled_policies
   where policy_name = v_pol and (entity_name <> v_usr or enabled_option <> 'BY USER');
  if n > 0 then raise_application_error(-20001, 'policy habilitada para outra entidade ou com EXCEPT; remova fora do monitor'); end if;
$POLCHK
  select count(*) into n from audit_unified_enabled_policies where policy_name = v_pol and entity_name = v_usr and enabled_option = 'BY USER';
  if n > 0 then execute immediate 'NOAUDIT POLICY ' || v_pol || ' BY ' || v_usr; end if;
  execute immediate 'DROP AUDIT POLICY ' || v_pol;
end;
/" || { msg="$msg (a policy pode ter sido desabilitada para $u mesmo assim; confira na lista)"; return 0; }
  traced_del "POL:$pol"
  v5_refresh; forcar=1
  msg="OK: policy $pol removida (NOAUDIT e DROP)."
  return 0
}

v5_key() {
  if pequeno && [ "$1" != IGN ]; then msg="terminal pequeno: aumente a janela (mínimo 60x15)"; return 0; fi
  lst_nav "$1" && return 0
  case "$1" in
    m)
      if [ "$m5" = A ]; then m5=B; msg="Modo: policies."; else m5=A; msg="Modo: eventos."; fi
      lst_reset; need=1; forcar=1 ;;
    f)
      if [ "$m5" != A ]; then msg="f (DML/todas) vale no modo eventos (m)."
      elif [ "$f5" = dml ]; then f5=todas; lst_reset; need=1; forcar=1; msg="Filtro: todas."
      else f5=dml; lst_reset; need=1; forcar=1; msg="Filtro: DML."; fi ;;
    c) if [ "$m5" = B ]; then v5_criar; else msg="c cria policy: vale no modo policies (m)."; fi ;;
    X)
      if [ "$m5" != B ]; then msg="X remove policy: vale no modo policies (m)."; else v5_remover; fi ;;
    x) if [ "$m5" = B ]; then msg="Use X (maiúsculo) para remover."; else msg="X remove policy: vale no modo policies (m)."; fi ;;
    *) kcomum "$1" || return 1 ;;
  esac
  return 0
}

v5_help() {
  hsec "Esta view (m alterna eventos e policies)"
  hl "  Eventos: UNIFIED_AUDIT_TRAIL do usuário (10 min, até 100, novos embaixo);"
  hl "  {f} alterna DML e todas as ações. MERGE aparece como INSERT/UPDATE/DELETE."
  hl "  Não mostra SELECT nem plano/tempo. Mínimo 30 s; consulta lenta (20 s)"
  hl "  pausa a view ({p} retoma)."
  hl "  Policies: lista AUDIT_UNIFIED_POLICIES e a habilitação (HAB) do usuário."
  hl "  Só MONITOR_DML_<USUARIO> é ALTERA: {c} cria e habilita (ACTIONS $POL_ACTIONS);"
  hl "  {X} faz NOAUDIT e DROP (aborta com outra entidade/EXCEPT). Pedem CONFIRMA."
  hsec "Aviso"
  echo "  AUDIT/NOAUDIT só valem p/ sessões NOVAS. Audita TODO DML; grava SQL"
  echo "  e BINDS reais no AUDSYS (dado pessoal); persiste ao sair (DBMS_AUDIT_MGMT)."
  echo "  ORA-01031/00942: precisa de AUDIT_ADMIN/AUDIT_VIEWER ou SYSDBA."
}

# =====================================================================
# 7. LAÇO PRINCIPAL
# =====================================================================
modo_monitor() {
  [ $# -le 2 ] || { uso; exit 1; }
  [ $# -eq 0 ] || [[ "$1" =~ $re_user ]] || die "USUARIO inválido."
  seg=5
  if [ $# -eq 2 ]; then
    seg=$2
    num "$seg" SEG
    [ ${#seg} -le 4 ] || die "SEG deve estar entre 1 e 3600."
    seg=$((10#$seg))
    { [ "$seg" -ge 1 ] && [ "$seg" -le 3600 ]; } || die "SEG deve estar entre 1 e 3600."
  fi
  { [ -t 0 ] && [ -t 1 ]; } || die "o monitor exige terminal interativo (stdin e stdout)."
  amb
  if [ $# -ge 1 ]; then u=$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')   # com usuário: direto na view 1
  else menu_inicial 1; fi                                                  # sem argumentos: menu inicial
  MENU_ID=$(san "${ORACLE_SID}@${HOSTNAME%%.*}")

  trap term_sair EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
  trap '' TSTP    # Ctrl+Z ignorado: suspender deixaria o terminal em modo cru
  trap 'RESIZE=1' WINCH
  cores_init
  term_entrar
  tamanho

  local rc oldmsg ef om
  while :; do
    if [ "$RESIZE" -eq 1 ]; then tamanho; RESIZE=0; F_CLEAR=1; fi
    if [ "$inmenu" -eq 0 ]; then   # no menu não há consulta ao banco
      ef=$seg; if [ "$view" -eq 5 ] && [ "$seg" -lt 30 ]; then ef=30; fi   # view 5: UNIFIED_AUDIT_TRAIL é lenta, mínimo 30 s
      if [ "$need" -eq 1 ] || { [ "$pausa" -eq 0 ] && [ "$pausa_auto" -eq 0 ] && [ $((SECONDS-last_ref)) -ge "$ef" ]; }; then
        if [ "$need" -eq 1 ]; then   # mostra que está consultando (a tela fica parada até o sqlplus voltar)
          om=$msg; msg="Atualizando..."; draw
          [ "$om" = "Atualizando..." ] || msg=$om   # o aviso anterior (entrada da aba, usuário) volta
        fi
        vdisp refresh; need=0; tick=1
        [ "$msg" != "Atualizando..." ] || msg=""
      fi
      if [ "$tick" -eq 1 ] && { [ "$pausa" -eq 0 ] || [ "$forcar" -eq 1 ]; }; then vdisp tick; fi
      tick=0; forcar=0
    fi
    draw
    le_tecla; rc=$?
    if [ $rc -eq 1 ]; then tick=1; continue; fi   # tempo esgotado (ou WINCH): próximo ciclo
    [ $rc -eq 0 ] || exit 0                        # stdin fechado
    oldmsg=$msg; msg=""
    if [ "$KEY" = IGN ]; then msg=$oldmsg
    elif [ "$inmenu" -eq 1 ]; then menu_key "$KEY" || tecla_nada "$oldmsg"
    else
      case "$KEY" in
        q) exit 0 ;;
        h) ajuda ;;
        0) menu_abrir ;;
        [1-5]) mudar_view "$KEY" ;;
        TAB) mudar_view $((view % NVIEWS + 1)) ;;
        ENTER) msg=$oldmsg ;;
        *) vdisp key "$KEY" || tecla_nada "$oldmsg" ;;
      esac
    fi
  done
}

# =====================================================================
# 8. SUBCOMANDO feed (offline: sem terminal, sem sqlplus)
# =====================================================================
modo_feed() {
  [ $# -eq 1 ] || [ $# -eq 2 ] || { uso; exit 1; }
  local arq=$1 nl=${2:-30} sz prev cnt st
  trc_nome_ok "$arq" || die "ARQUIVO inválido (use caracteres simples e extensão .trc, sem '..' nem '-' no início)."
  [ ! -L "$arq" ] || die "ARQUIVO é link simbólico; recusado."
  [ -f "$arq" ] || die "arquivo não existe ou não é arquivo comum: $arq"
  num "$nl" N
  [ ${#nl} -le 3 ] || die "N deve estar entre 1 e 200."
  nl=$((10#$nl))
  { [ "$nl" -ge 1 ] && [ "$nl" -le 200 ]; } || die "N deve estar entre 1 e 200."
  sz=$(stat -c %s -- "$arq" 2>/dev/null)
  [[ "$sz" =~ ^[0-9]+$ ]] || die "não consegui ler o tamanho de $arq."
  T_OFF=0
  [ "$sz" -le 52428800 ] || T_OFF=-1   # acima de 50 MB: só a cauda de 2 MB
  while :; do
    prev=$T_OFF
    trc_ler "$arq" 1048576 || die "falha ao ler $arq."
    [ "$T_OFF" -gt "$prev" ] || break
    [ "$T_OFF" -lt "$sz" ] || break
  done
  cnt=${#EVD[@]}
  st=$((cnt-nl)); [ "$st" -ge 0 ] || st=0
  [ "$cnt" -eq 0 ] || printf '%s\n' "${EVD[@]:st}"
  echo "feed: $CNT_D eventos DML ($CNT_A de todos os SQLs dep=0) em $T_OFF bytes lidos; mostrados os últimos $((cnt-st))." >&2
  exit 0
}

# =====================================================================
# 9. DISPATCH DOS SUBCOMANDOS (monitor / feed / ajuda)
# =====================================================================
cmd=${1:-}
case "$cmd" in
  "") modo_monitor ;;   # sem argumentos: menu inicial
  -h|--help|help) uso; exit 0 ;;
  feed) shift; modo_feed "$@" ;;
  *) modo_monitor "$@" ;;
esac
