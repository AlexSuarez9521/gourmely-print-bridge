#!/bin/bash
# visita.sh <paso>: la instalación definitiva de GourmelyPrint 0.2.0 en una tienda.
# La tienda está en tienda.env, junto a este archivo: equipo, usuario, carpeta y huella de hoy.
#
#   mirar  copiar  antivirus  instalar  comprobar  papel-caja  apagar-prender  papel-2  comprobar  limpiar  mañana
#   volver            deja otra vez el programa de antes; sirve en cualquier momento
#   otra-noche        guarda lo de esta visita y empieza de cero otro día
#
# Cada paso dice QUÉ DECIRLE al dueño, qué se vio, y termina en SEGUIR o PARAR.
# Pedir otra vez un paso no lo repite allá: muestra cómo va o cómo terminó.
# Código: 0 seguir, 1 parar, 3 allá sigue trabajando (pedir otra vez el mismo paso), 10 quedó el programa de antes.
set -uo pipefail
V=$(cd "$(dirname "$0")" && pwd); O=${VISITA_TOOLS:-$V/../tools-2026-12-30}
R=${VISITA_REGISTRO:-$V/registro}; PAUSA=${VISITA_PAUSA:-5}; LIMITE=${VISITA_LIMITE:-1200}; CONGELADO=${VISITA_CONGELADO:-300}
export TMPDIR=${TMPDIR:-/tmp}
. "$V/tienda.env" || exit 2; : "$EQUIPO $USUARIO $RV $VIEJO"; export EQUIPO
NUEVO=FCEFDF95EC932FB805B4F4EDDF969CDB5227177246299C60C298E04B68423F17
umask 077; mkdir -p "$R"
PASO=${1:-}; MAS=${2:-}
case $PASO in ma*ana) PASO=mañana;; esac
LOG=$R/visita.log
if [ -z "${VISITA_DENTRO:-}" ]; then
  export VISITA_DENTRO=1; echo "=== $(date '+%Y-%m-%d %H:%M:%S') $PASO $MAS" >>"$LOG"
  bash "$0" "$@" 2>&1 | tee -a "$LOG"; exit "${PIPESTATUS[0]}"
fi
EMPEZO=$(date +%s)

# ---- hablar ------------------------------------------------------------------
di()     { echo "DILE AL DUEÑO: «$1»"; }
ve()     { echo "   $1"; }
fin()    { echo "($(( $(date +%s) - EMPEZO )) s)"; exit "$1"; }
seguir() { : >"$R/ok-$PASO"; echo "SEGUIR: $1"; fin 0; }
parar()  { echo "PARAR: $1"; fin 1; }
hecho()  { [ -e "$R/ok-$1" ] || parar "falta el paso «$1»."; }

# ---- la conexión -------------------------------------------------------------
SSH="-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=3"
limpio() { LC_ALL=C tr -cd '\11\12\40-\176' | grep -v CLIXML; }
val() { printf '%s\n' "$OUT" | sed -n "s/^$1=//p" | head -1; }
texto() { val "$1" | base64 -d 2>/dev/null; }
# Bien solo si la respuesta llegó completa. Nunca se calla el código.
completo() { printf '%s\n' "$OUT" | grep -q '^FIN=1$'; }
corto() { OUT=$(bash "$V/pb.sh" "$V/remoto/$1.ps1" "${2:-60}" </dev/null); completo; }
remoto() { # segundos, argumentos de visita.ps1
  local s=$1; shift; local t; t=$(mktemp "$TMPDIR/visita.XXXXXX")
  timeout "$s" ssh $SSH "$EQUIPO" "powershell -NoProfile -ExecutionPolicy Bypass -File $RV\\visita.ps1 $*" </dev/null >"$t" 2>&1; RC=$?
  OUT=$(limpio <"$t"); rm -f "$t"; completo
}
insistir() { local i; for i in 1 2 3 4 5 6; do remoto "$@" && return 0; [ -n "$(val ERROR)" ] && return 1; sleep "$PAUSA"; done; return 1; }
servidor() { OUT=$(bash "$O/o.sh" "$V/$1" 2>&1); printf '%s\n' "$OUT" | grep -q '^ESTACION_HACE='; }
ayudante() {
  timeout 40 ssh $SSH "$EQUIPO" "if not exist $RV\\kit mkdir $RV\\kit" </dev/null || parar "no hay conexión (código $?)."
  timeout 60 scp -q $SSH "$V/remoto/visita.ps1" "$V/remoto/cartel.ps1" "$EQUIPO:visita/" </dev/null || parar "no pasó el ayudante (código $?). Pide otra vez «$PASO»."
}
num() { case "$1" in ''|*[!0-9]*) echo 999999;; *) echo "$1";; esac; }

# ---- lo que se mira antes ----------------------------------------------------
MAL=0
exige() { if [ "$2" = "$3" ]; then ve "bien  $1: $2"; else ve "MAL   $1: «$2», debía ser «$3»"; MAL=1; fi; }
hasta() { if [ "$(num "$2")" -le "$3" ]; then ve "bien  $1: $2"; else ve "MAL   $1: «$2», el máximo es $3"; MAL=1; fi; }
libre() {
  servidor servidor.sql || { ve "MAL   el servidor no contestó: $OUT"; MAL=1; return; }
  local a; a=$(val ABIERTOS); exige "pedidos abiertos" "${a%% *}" 0
  a=$(val CAJA); exige "caja" "${a%% *}" closed
  exige "papeles esperando" "$(val PENDIENTES)" 0
  hasta "segundos desde que la estación saludó" "$(val ESTACION_HACE)" 90
}
equipo() {
  corto mirar-1 60 || { ve "MAL   el computador no contestó completo: $(printf '%s' "$OUT" | tail -2)"; MAL=1; return; }
  local u; u=$(val USUARIO); AHORA=$(val AHORA)
  ve "      $(val WINDOWS), prendido desde el $(val ARRANQUE)"
  exige "quién tiene la sesión" "$u" "$USUARIO"
  exige "escritorios abiertos" "$(val ESCRITORIOS)" 1
  exige "corriente" "$(val CORRIENTE | cut -c1-9)" enchufado
  if [ "$(num "$(val DISCO_GB)")" -ge 5 ] && [ -n "$(val DISCO_GB)" ]; then ve "bien  disco libre: $(val DISCO_GB) GB"; else ve "MAL   disco libre: «$(val DISCO_GB)» GB"; MAL=1; fi
  exige "conectado con GourmelyHub" "$(val CONECTADO)" True
  local q; for q in CAJA COCINA TIRILLA; do u=$(val COLA_$q); exige "papeles en la cola $q" "${u%% *}" 0; done
  u=$(printf '%s\n' "$OUT" | sed -n 's/^OTRA_COLA=//p' | tr '\n' ' '); [ -n "$u" ] && ve "nota  otras colas con papeles viejos, se dejan quietas: $u"
  exige "tareas de las pruebas" "$(val TAREAS_PRUEBA)" 0
}

# ---- trabajo largo, allá -----------------------------------------------------
# Deja en COD el código de salida, en FASE cómo quedó, y no corta el trabajo.
congelado() {
  ve "lleva $((CONGELADO / 60)) minutos sin contestar"
  di "¿Se mueve el mouse y cambia la hora en la pantalla? Si no, deja oprimido el botón de encendido hasta que se apague, préndelo y entra con la clave de siempre."
  ve "si sí se mueve, es solo la conexión: allá sigue. Guía: «Si el computador se congela»"
}
visto_aviso=''
largo() {
  local n; n=$1-$(hoy); local otra=''; [ "$MAS" = otra ] && otra='-Otra'; [ "$MAS" = sin-aviso ] && otra='-Otra -SinAviso'
  if ! insistir 90 "-Haz lanzar -Nombre $n $otra"; then
    remoto 30 "-Haz seguir -Nombre $n" && [ "$(val CORRE)" != nunca ] || { ve "allá dijo: $(printf '%s' "$OUT" | tail -2) (código $RC)"; parar "no se pudo empezar. No cambió nada. Pide otra vez el mismo paso."; }
  fi
  case $(val YA) in empezo|corre) ve "ya estaba en marcha: solo se mira";; termino) ve "ya había terminado: este es el resultado";; esac
  local t0 visto='' perdida=0 f avisado=0; t0=$(date +%s); local lejos=$t0
  while :; do
    if remoto 40 "-Haz seguir -Nombre $n"; then
      [ $perdida = 1 ] && ve "volvió la conexión"; perdida=0; lejos=$(date +%s)
      f=$(texto BITACORA | tail -1 | cut -c12-110); FASE=$(val FASE)
      [ -z "$visto_aviso" ] && [ -n "$(val AVISO)" ] && { visto_aviso=1; ve "bien  el aviso ya está en $(val AVISO_PANTALLAS) pantallas, encima de todo"; }
      [ -n "$f" ] && [ "$f" != "$visto" ] && { ve "va en: $f"; visto=$f; }
      COD=$(val SALIDA); local c ts; c=$(val CORRE); ts=$(val TAREA_SETUP)
      case $c in
        termino) case $n in antivirus*) return;; esac
          # «1» con la tarea del instalador viva: el computador termina solo.
          if [ "$COD" != 1 ] || [ "$ts" = 0 ]; then return; fi;;
        cortado) if [ "$ts" = 0 ]; then
            case $FASE in done) COD=0;; returned) COD=10;; *) COD='ninguno (se cortó allá)';; esac; return; fi;;
        nunca) parar "allá no hay ningún «$PASO» empezado.";;
      esac
      if [ "$ts" = 0 ]; then case "$c$FASE" in terminodone) COD=0; return;; terminoreturned) COD=10; return;; esac; fi
    elif [ $perdida = 0 ]; then perdida=1; ve "sin conexión (código $RC). Allá sigue solo; se vuelve a intentar"; fi
    if [ $avisado = 0 ] && [ $(( $(date +%s) - lejos )) -ge "$CONGELADO" ]; then avisado=1; congelado; fi
    if [ $(( $(date +%s) - t0 )) -ge "$LIMITE" ]; then echo "SIGUE TRABAJANDO: no toquen nada. Pide otra vez «visita.sh $PASO»."; fin 3; fi
    sleep "$PAUSA"
  done
}
aviso() { # se miró la pantalla de verdad, segundo a segundo
  local i; for i in 1 2 3 4 5 6 7 8; do [ "$(val AVISO_CERRADO)" = si ] && break; sleep "$PAUSA"; insistir 40 "-Haz seguir -Nombre $1-$(hoy)"; done
  if [ -z "$(val AVISO)" ]; then ve "nota  el aviso no se vio en la pantalla"; return; fi
  ve "bien  el aviso se vio de $(val AVISO), en $(val AVISO_PANTALLAS) pantallas; el «ya se puede usar», $(val AVISO_FINAL) s"
  [ "$(val AVISO_CERRADO)" = si ] || ve "nota  el aviso todavía no se ha quitado; se quita solo cuando el trabajo termina"
  [ "$(val AVISO_HUECOS)" = 0 ] || ve "nota  algo lo tapó $(val AVISO_HUECOS) s"
}
muestra() {
  echo "CÓDIGO DE SALIDA DEL $1: $COD"; ve "tardó allá: $(val SEGUNDOS) s como máximo; quedó en: ${FASE:-sin fase}"
  texto TEXTO | grep -v '^[[:space:]]*$' | tail -6 | sed 's/^/   dijo: /'
  { texto BITACORA; echo; } | grep . | sed 's/^/   | /'; texto BITACORA >"$R/setup-$PASO.log"
}

# ---- cómo quedó --------------------------------------------------------------
estado() { insistir 60 "-Haz estado $*"; }
nuevo() {
  exige "servicio" "$(val SERVICIO)" Running; exige "arranca con Windows" "$(val ARRANQUE_SERVICIO)" Auto
  exige "versión" "$(val VERSION)" 0.2.0; exige "conectado con GourmelyHub" "$(val CONECTADO)" True
  exige "huella del programa nuevo" "$(val EXE)" $NUEVO
  exige "procesos del programa nuevo" "$(val NUEVOS)" 2; exige "de esos, dentro de una sesión" "$(val NUEVOS_FUERA)" 0
  exige "programas viejos abiertos" "$(val VIEJOS)" 0; exige "arranques viejos al entrar" "$(val ENTRADAS)" 0
  exige "en la lista de programas" "$(val LISTADOS)" 0.2.0; exige "papeles fallidos" "$(val FALLIDOS)" 0
  local q; for q in CAJA COCINA TIRILLA; do exige "cola $q" "$(val COLA_$q)" 0; done
  case "$(val TAREAS)" in
    '') ve "bien  no quedó ninguna tarea";;
    'GourmelyPrint Setup') ve "nota  quedó la tarea que vigila (caso «watching»). No es falla: anotarlo y mirarlo mañana";;
    *) ve "MAL   tareas: $(val TAREAS)"; MAL=1;;
  esac
}
espera_estacion() { # la plataforma la ve después de instalar
  local i a; for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24; do
    servidor servidor.sql && a=$(val ESTACION_HACE) && [ "$(num "$a")" -le 70 ] && { ve "bien  la plataforma la vio hace $a s"; return; }
    sleep "$PAUSA"
  done; ve "MAL   la plataforma no la ve (hace «${a:-?}» s)"; MAL=1
}
hoy() { [ -s "$R/dia" ] || date +%Y%m%d%H%M%S >"$R/dia"; cat "$R/dia"; }
papel() { # título
  local k=$R/n-$PASO n
  case $MAS in
    si) [ -e "$k" ] || parar "todavía no se ha mandado ese papel."; ve "el dueño lo vio: $(date '+%H:%M:%S')"; seguir "$2";;
    no|otra) n=$(cat "$k" 2>/dev/null || echo 0)
      [ "$n" -ge 2 ] && parar "van dos papeles y no salió. Usa «visita.sh volver»."; echo $((n+1)) >"$k";;
    *) [ -e "$k" ] || echo 1 >"$k";;
  esac
  n=$(cat "$k"); insistir 60 "-Haz papel -Nombre $(hoy)-$PASO-$n -Titulo $1-$n" || { ve "allá dijo: $(val ERROR) (código $RC)"; echo "MIRA EL PAPEL: si salió, «visita.sh $PASO si». Si no, «visita.sh $PASO otra»."; fin 1; }
  if [ "$(val PAPEL_OK)" != True ] || [ "$(val COLA_CAJA)" != 0 ]; then
    ve "MAL   el programa dijo «$(val PAPEL_OK) $(val PAPEL_DICE)», cola $(val COLA_CAJA)"
    echo "MIRA EL PAPEL: si salió, «visita.sh $PASO si». Si no, revisen rollo y luz y «visita.sh $PASO otra»."; fin 1
  fi
  ve "bien  la impresora CAJA recibió el papel número $n y la cola quedó vacía"
  echo "FALTA EL OJO: si salió, «visita.sh $PASO si». Si no salió, «visita.sh $PASO otra» (una sola vez)."; fin 0
}

echo "[$(date +%H:%M:%S)] $PASO $MAS"
case $PASO in
mirar)
  di "Voy a mirar que todo esté cerrado y quieto; por ahora no toquen nada."
  libre; equipo; exige "versión de hoy" "$(val VERSION)" 0.1.9; exige "programas abiertos" "$(val PROGRAMAS)" 1
  exige "huella del programa de hoy" "$(val EXE)" $VIEJO; exige "servicio" "$(val SERVICIO)" ""
  exige "instalación a medias" "$(val TAREA_SETUP)" 0
  if corto mirar-2 60; then
    exige "antivirus de Windows" "$(val DEFENDER)" Normal; exige "protección encendida" "$(val PROTECCION)" True
    hasta "días de las firmas" "$(val FIRMAS_DIAS)" 7; ve "      antivirus que hay: $(val ANTIVIRUS)"
    exige "Windows pide reiniciar" "$(val REINICIO_PENDIENTE)" False; exige "instalaciones de otros a medias" "$(val DESHACER)" 0
  else ve "MAL   no contestó lo del antivirus"; MAL=1; fi
  [ $MAL = 0 ] || parar "algo no está como debe (las líneas MAL). No se ha cambiado nada; la guía dice qué hacer con cada una."
  seguir "visita.sh copiar";;
copiar)
  hecho mirar; di "Estoy pasando el programa nuevo al computador; todavía no cambia nada."
  (cd "$V/kit" && { if command -v sha256sum >/dev/null; then sha256sum -c ../kit.sha256; else shasum -a 256 -c ../kit.sha256; fi; } >/dev/null 2>&1) || parar "la carpeta de este lado no coincide con sus huellas."
  ayudante
  iguales() { insistir 60 "-Haz huellas" && [ "$(printf '%s\n' "$OUT" | grep -E '^[0-9a-f]{64}  ' | sort)" = "$(sort "$V/kit.sha256")" ]; }
  if iguales; then ve "ya estaba completo allá"; else
    (cd "$V/kit" && timeout 900 scp -q $SSH *.ps1 *.msi version.txt SHA256SUMS "$EQUIPO:visita/kit/" </dev/null) || parar "la copia se cortó (código $?). Pide otra vez «copiar»."
    iguales || { printf '%s\n' "$OUT" | head -12; parar "lo que llegó no es igual. Pide otra vez «copiar»; si se repite, no instalar hoy."; }
  fi
  ve "bien  los $(wc -l <"$V/kit.sha256" | tr -d ' ') archivos de allá son iguales a los de aquí"; seguir "visita.sh antivirus";;
antivirus)
  hecho copiar; di "El antivirus de ustedes está revisando el programa nuevo antes de usarlo."
  largo antivirus; muestra ANTIVIRUS
  [ "$COD" = 0 ] || parar "no instalar hoy (0 = limpio, 2 = encontró algo o no pudo revisar, 30 = el instalador diría que no). Nada cambió."
  ve "bien  limpio, y el instalador dice que puede"; seguir "visita.sh instalar";;
instalar)
  hecho antivirus
  di "Ahora sí lo voy a instalar: va a salir un aviso grande en la pantalla; por favor no toquen ni apaguen nada hasta que yo les diga."
  if ! insistir 40 "-Haz seguir -Nombre instalar-$(hoy)"; then parar "no hay conexión. No ha cambiado nada."; fi
  if [ "$(val CORRE)" = nunca ] || [ "$MAS" = otra ] || [ "$MAS" = sin-aviso ]; then
    [ "$MAS" = otra ] && { [ -e "$R/segunda" ] && parar "ya se intentó dos veces. No instalar hoy."; }
    libre; equipo; exige "versión de hoy" "$(val VERSION)" 0.1.9
    [ $MAL = 0 ] || parar "algo cambió desde que se miró. No se ha instalado nada."
    [ "$MAS" = otra ] && : >"$R/segunda"
  fi
  largo instalar; muestra INSTALADOR
  aviso instalar
  [ "$COD" = 0 ] && [ "$FASE" = returned ] && parar "se instaló, pero después se volvió al programa de antes. No repetir hoy; para otro día, «visita.sh otra-noche»."
  case $COD in
    0) seguir "visita.sh comprobar";;
    40) parar "el aviso no salió en la pantalla y no se cambió nada. Que cierren lo que esté abierto y «visita.sh instalar otra». Si vuelve a pasar, con el dueño cuidando el computador: «visita.sh instalar sin-aviso».";;
    10) di "No se dejó instalar hoy; quedó el programa de siempre y pueden trabajar normal."
        echo "QUEDÓ EL PROGRAMA DE ANTES. No repetir hoy. Un papel para cerrar: «visita.sh papel-regreso»."; fin 10;;
    *) parar "no se instaló. Lee lo que «dijo»: si nada cambió y se puede arreglar, una sola vez más con «visita.sh instalar otra». Si no, hasta aquí.";;
  esac;;
comprobar)
  hecho instalar; di "Ya quedó puesto; estoy revisando que esté bien."
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do estado && [ "$(val CONECTADO)" = True ] && break; sleep "$PAUSA"; done
  completo || parar "el computador no contesta. Pide otra vez «comprobar»; si no vuelve, llama al dueño."
  nuevo; [ "$(val VENTANAS)" = 0 ] || ve "nota  hay una ventana del programa abierta"
  espera_estacion
  [ $MAL = 0 ] || parar "algo no quedó bien (las líneas MAL). Pide «comprobar» una vez más; si sigue, «visita.sh volver»."
  if [ -e "$R/ok-papel-2" ]; then seguir "visita.sh limpiar"; else seguir "visita.sh papel-caja"; fi;;
papel-caja)
  hecho comprobar; [ -n "$MAS" ] || di "Va a salir un papel de prueba en la caja; dime si salió completo."; papel "PAPEL" "visita.sh apagar-prender";;
apagar-prender)
  hecho papel-caja
  di "Apaga el computador como todas las noches, espera a que quede negro, préndelo otra vez y no entres con la clave hasta que yo te diga."
  if [ ! -s "$R/apagado-desde" ]; then estado || parar "el computador no contesta."; val AHORA >"$R/apagado-desde"; fi
  D=$(cat "$R/apagado-desde"); t0=$(date +%s); seapago=0; volvio=''
  while :; do
    if remoto 40 "-Haz estado -Desde $D"; then
      e=$(val ENCENDIO)
      if [ "$e" != no ] && [ -n "$e" ]; then
        [ -z "$volvio" ] && { volvio=$(date +%s); ve "bien  se apagó y prendió ($e, arranque $(val ENCENDIDO_TIPO))"; }
        [ "$(val SERVICIO)" = Running ] && [ "$(val CONECTADO)" = True ] && break
        [ $(( $(date +%s) - volvio )) -ge "${VISITA_VUELVE:-300}" ] && parar "prendió pero el programa no se conecta. Que entren con la clave y usa «visita.sh volver»."
      fi
    elif [ $seapago = 0 ]; then seapago=1; ve "el computador ya no contesta: se está apagando"; fi
    if [ $(( $(date +%s) - t0 )) -ge "$LIMITE" ]; then
      servidor servidor.sql; ve "la plataforma vio la estación hace $(val ESTACION_HACE) s"
      echo "SIGUE ESPERANDO: pregúntale al dueño si ya prendió. Pide otra vez «visita.sh apagar-prender»."; fin 3; fi
    sleep "$PAUSA"
  done
  exige "versión" "$(val VERSION)" 0.2.0; exige "programas viejos abiertos" "$(val VIEJOS)" 0
  if [ "$(val ESCRITORIOS)" = 0 ]; then ve "bien  nadie ha entrado y el programa ya está conectado"; else ve "nota  alguien ya entró: el papel vale, pero queda sin demostrar «sin entrar»"; fi
  [ $MAL = 0 ] || parar "usa «visita.sh volver»."
  seguir "visita.sh papel-2, ya, antes de que entren";;
papel-2)
  hecho apagar-prender
  if [ -z "$MAS" ] || [ "$MAS" = otra ]; then di "Sin entrar todavía con la clave: va a salir otro papel de prueba en la caja; dime si salió."
    estado && ve "escritorios abiertos en este momento: $(val ESCRITORIOS)"; fi
  [ "$MAS" = si ] && di "Ya pueden entrar con la clave de siempre; no debe salir ninguna ventana nueva."
  papel "DESPUES-DE-PRENDER" "cuando hayan entrado, visita.sh comprobar";;
volver)
  di "Voy a dejar el programa de antes; no apaguen nada hasta que yo les diga."
  t0=$(date +%s); avisado=0
  until remoto 40 "-Haz estado"; do
    [ $avisado = 0 ] && ve "sin conexión; se vuelve a intentar"; avisado=1
    [ $(( $(date +%s) - t0 )) -ge "$CONGELADO" ] && { congelado; parar "cuando hayan entrado con la clave, otra vez «visita.sh volver»."; }
    sleep "$PAUSA"
  done
  if [ "$(val SERVICIO)" = "" ] && [ "$(val VIEJOS)" = 1 ]; then ve "ya está el programa de antes, $(val VERSION)"
  else
    for i in $(seq 1 120); do [ "$(num "$(val ESCRITORIOS)")" -ge 1 ] && [ -n "$(val ESCRITORIOS)" ] && break
      [ "$i" = 1 ] && di "Entra con la clave de siempre, por favor; el programa de antes la necesita."; sleep "$PAUSA"; estado; done
    [ "$(val ESCRITORIOS)" = 0 ] && parar "nadie ha entrado con la clave. El programa nuevo sigue puesto. Que entren y pide otra vez «visita.sh volver»."
    largo volver; muestra REGRESO; aviso volver
    [ "$COD" = 0 ] || [ "$COD" = 10 ] || parar "no terminó de volver. Espera cinco minutos y pide «visita.sh volver otra»."
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24; do estado && [ "$(val CONECTADO)" = True ] && break; sleep "$PAUSA"; done
  fi
  exige "versión" "$(val VERSION)" 0.1.9; exige "programas abiertos" "$(val VIEJOS)" 1; exige "servicio nuevo" "$(val SERVICIO)" ""
  exige "conectado con GourmelyHub" "$(val CONECTADO)" True; espera_estacion
  [ $MAL = 0 ] || parar "mira las líneas MAL. Si no hay programa abierto, que el dueño reinicie y entre con la clave."
  di "Listo, quedó el programa de siempre y pueden trabajar normal."; seguir "visita.sh papel-regreso";;
papel-regreso) [ -n "$MAS" ] || di "Va a salir un último papel de prueba en la caja; dime si salió."; papel "PROGRAMA-DE-ANTES" "nada más por hoy";;
limpiar)
  ayudante
  insistir 90 "-Haz limpiar" || parar "no se pudo mirar: $(val ERROR)"
  if [ "$(val CUANTOS)" = 0 ]; then ve "no queda nada de las pruebas"; di "Quedó listo; mañana estoy pendiente desde que abran."; seguir "por hoy es todo; mañana, visita.sh mañana"; fi
  printf '%s\n' "$OUT" | sed -n 's/^ES_NUESTRO=/   /p'
  if [ "$MAS" != borrar ]; then val HUELLA >"$R/lista"; echo "ESTO ES LO QUE SE BORRARÍA, y nada más. Si está bien: «visita.sh limpiar borrar»."; fin 0; fi
  [ -s "$R/lista" ] && [ "$(cat "$R/lista")" = "$(val HUELLA)" ] || parar "la lista cambió o no se había mostrado. Pide primero «visita.sh limpiar»."
  di "Estoy quitando lo que quedó de las pruebas de estos días."
  insistir 150 "-Haz borrar -Huella $(cat "$R/lista")" || parar "no se borró: $(val ERROR)"
  printf '%s\n' "$OUT" | grep -E '^(NO_)?BORRADO=' | sed 's/^/   /'
  [ "$(val QUEDAN)" = 0 ] || parar "quedó algo sin borrar. No afecta la impresión; anotarlo."
  di "Quedó listo; mañana estoy pendiente desde que abran."; seguir "por hoy es todo; mañana, visita.sh mañana";;
mañana)
  di "Buenos días, estoy mirando desde aquí que todo haya amanecido bien; ustedes trabajen normal."
  servidor servidor-manana.sql || { ve "MAL   el servidor no contestó"; MAL=1; }
  printf '%s\n' "$OUT" | grep -E '^(HOY_|ULTIMA)' | sed 's/^/   /'
  hasta "segundos desde que la estación saludó" "$(val ESTACION_HACE)" 90; exige "papeles esperando de más" "$(val ATASCADOS)" 0; exige "papeles fallidos" "$(val MALOS)" 0
  A=''; if estado; then [ "$(val EXE)" = $NUEVO ] && [ "$(val SERVICIO)" = Running ] || A=1; nuevo; ve "      escritorios abiertos: $(val ESCRITORIOS)"; else ve "MAL   el computador no contesta"; MAL=1; fi
  if insistir 60 "-Haz amenazas"; then [ "$(val AMENAZAS)" = 0 ] || A=1; exige "avisos del antivirus sobre el programa" "$(val AMENAZAS)" 0; exige "protección encendida" "$(val PROTECCION)" True; else ve "MAL   no contestó lo del antivirus"; MAL=1; fi
  [ -z "$A" ] || parar "el programa nuevo no está trabajando; pudo ser el antivirus. Que entren con la clave y, ya, «visita.sh volver». No saques nada de la cuarentena."
  [ $MAL = 0 ] || parar "mira las líneas MAL. Si una comanda no sale: «visita.sh volver» y la guía."
  echo "SEGUIR: todo bien. Quédate mirando la primera comanda y el primer recibo; repite este paso cuando quieras."; fin 0;;
otra-noche) # empezar de cero otro día; guarda lo de esta visita
  mv "$R" "$R-$(date +%Y%m%d-%H%M%S)"; echo "Guardado. Empieza otra vez por «visita.sh mirar»."; exit 0;;
*) sed -n '2,12p' "$0"; exit 2;;
esac
