#!/bin/sh

# Script de instalacao para Haval App Tool (Haval H6 / GWM)
# Baseado na revisao do script da issue tontonhaval/haval-tool#3.
# Compativel com POSIX sh / Android mksh / toybox.

# Configuracoes (podem ser sobrescritas via variaveis de ambiente)
WORK_DIR="${WORK_DIR:-/data/local/tmp}"
HAVAL_REPO="${HAVAL_REPO:-bobaoapae/haval-app-tool-multimidia}"
HAVAL_REF="${HAVAL_REF:-a7533456bc0f0a4ee751e8bf66c092d59f5fd0e1}"
SHIZUKU_REPO="${SHIZUKU_REPO:-RikkaApps/Shizuku}"
SHIZUKU_APK_URL="${SHIZUKU_APK_URL:-}"
HAVAL_APK_URL="${HAVAL_APK_URL:-}"
INJECT_WAIT_SECONDS="${INJECT_WAIT_SECONDS:-4}"
KEEP_FRIDA_RUNNING="${KEEP_FRIDA_RUNNING:-false}"
SKIP_CHECKSUM="${SKIP_CHECKSUM:-false}"

DEFAULT_HAVAL_REPO="bobaoapae/haval-app-tool-multimidia"
DEFAULT_HAVAL_REF="a7533456bc0f0a4ee751e8bf66c092d59f5fd0e1"

SHA256_FRIDASERVER="34d4797d9507d8c051ec74a6385d68732ff04a276fd7e6df09ec589d800969c5"
SHA256_FRIDAINJECT="bdfa97cdd84ca678c5e5eea9eb6625c9528acff32b4f9413f1e5c58a3d15222e"
SHA256_SYSTEM_SERVER_JS="db6eb882f2e22d560e703a402235b77cef79fd065ff65c0b1aa26b2d93bcafac"

SHIZUKU_PACKAGE="moe.shizuku.privileged.api"
HAVAL_PACKAGE="br.com.redesurftank.havalshisuku"
MAX_HAVAL_UID=10999
INJECT_LOG="fridainject.log"

# Estado interno
ROLLBACK_ENABLED=true
CLEANUP_IN_PROGRESS=false
IN_WORK_DIR=false
INJECT_PID=""

log() {
    echo "[$1] $(date +%H:%M:%S) $2"
}

die() {
    log "ERR" "$1"
    exit 1
}

require_root() {
    uid="$(id -u 2>/dev/null || echo "")"
    if [ "$uid" != "0" ]; then
        die "Execute este script como root (uid 0). UID atual: ${uid:-desconhecido}"
    fi
}

is_running() {
    proc_name="$1"
    pidof "$proc_name" >/dev/null 2>&1 || pgrep "$proc_name" >/dev/null 2>&1
}

stop_process() {
    proc_name="$1"
    pkill -f "$WORK_DIR/$proc_name" 2>/dev/null || pkill "$proc_name" 2>/dev/null || true
    if is_running "$proc_name"; then
        sleep 1
    fi
}

cleanup() {
    status=$?
    if [ "$CLEANUP_IN_PROGRESS" = "true" ]; then
        exit "$status"
    fi
    CLEANUP_IN_PROGRESS=true

    if [ -n "$INJECT_PID" ]; then
        kill "$INJECT_PID" 2>/dev/null || true
        INJECT_PID=""
    fi

    if [ "$status" -ne 0 ] && [ "$ROLLBACK_ENABLED" = "true" ]; then
        log "INFO" "Executando rollback..."
        stop_process "fridainject"
        stop_process "fridaserver"
        if [ "$IN_WORK_DIR" = "true" ]; then
            rm -f "$WORK_DIR/shizuku.apk" "$WORK_DIR/haval.apk" "$WORK_DIR"/*.tmp "$WORK_DIR/$INJECT_LOG" 2>/dev/null || true
        fi
        log "INFO" "Rollback concluido"
    elif [ "$status" -eq 0 ]; then
        if [ "$IN_WORK_DIR" = "true" ]; then
            rm -f "$WORK_DIR/shizuku.apk" "$WORK_DIR/haval.apk" "$WORK_DIR"/*.tmp "$WORK_DIR/$INJECT_LOG" 2>/dev/null || true
        fi
        if [ "$KEEP_FRIDA_RUNNING" != "true" ]; then
            stop_process "fridainject"
            stop_process "fridaserver"
            log "INFO" "fridaserver encerrado apos instalacao (defina KEEP_FRIDA_RUNNING=true para manter ativo)"
        fi
    fi

    exit "$status"
}
trap cleanup EXIT

get_latest_release() {
    repo="${1#https://github.com/}"
    repo="${repo%.git}"
    repo="${repo%/}"
    release_url="$(
        curl -fsSL --retry 3 --connect-timeout 15 \
            "https://api.github.com/repos/$repo/releases/latest" |
        grep '"browser_download_url"' |
        cut -d'"' -f4 |
        grep -E '\.apk$' |
        head -n 1
    )"
    printf '%s\n' "$release_url"
}

file_matches_sha256() {
    file_path="$1"
    expected="$2"

    if [ "$SKIP_CHECKSUM" = "true" ] || [ -z "$expected" ]; then
        return 1
    fi
    if [ ! -f "$file_path" ] || [ ! -s "$file_path" ]; then
        return 1
    fi
    if ! command -v sha256sum >/dev/null 2>&1; then
        return 1
    fi

    hash_out="$(sha256sum "$file_path" 2>/dev/null)" || return 1
    set -- $hash_out
    [ "$1" = "$expected" ]
}

verify_sha256() {
    file_path="$1"
    expected="$2"
    label="$3"

    if [ "$SKIP_CHECKSUM" = "true" ] || [ -z "$expected" ]; then
        return 0
    fi
    if ! command -v sha256sum >/dev/null 2>&1; then
        log "WARN" "sha256sum nao disponivel; pulando verificacao de integridade para $label"
        return 0
    fi

    hash_out="$(sha256sum "$file_path" 2>/dev/null)" || die "Falha ao calcular SHA-256 de $label"
    set -- $hash_out
    actual="$1"

    if [ "$actual" != "$expected" ]; then
        die "SHA-256 invalido para $label (esperado: $expected, obtido: $actual)"
    fi
    log "INFO" "SHA-256 verificado para $label"
}

download() {
    url="$1"
    dest="$2"
    label="$3"
    expected_sha256="${4:-}"
    tmp_dest="${dest}.tmp"

    if file_matches_sha256 "$dest" "$expected_sha256"; then
        log "INFO" "Reutilizando $label ja existente (SHA-256 valido)"
        return 0
    fi

    [ -n "$url" ] || die "URL vazia para $label"
    rm -f "$tmp_dest"
    log "INFO" "Baixando $label..."
    curl -fL --retry 3 --connect-timeout 15 --progress-bar -o "$tmp_dest" "$url" || {
        rm -f "$tmp_dest"
        die "Falha no download de $label"
    }
    if [ ! -f "$tmp_dest" ] || [ ! -s "$tmp_dest" ]; then
        rm -f "$tmp_dest"
        die "Arquivo $tmp_dest vazio ou inexistente"
    fi
    verify_sha256 "$tmp_dest" "$expected_sha256" "$label"
    mv "$tmp_dest" "$dest" || die "Falha ao mover $tmp_dest para $dest"
}

install_app() {
    apk_path="$1"
    app_name="$2"
    pkg_name="$3"

    if [ ! -f "$apk_path" ] || [ ! -s "$apk_path" ]; then
        die "$apk_path nao encontrado ou vazio"
    fi

    log "INFO" "Instalando $app_name..."
    install_rc=0
    install_out=""

    if command -v pm >/dev/null 2>&1; then
        install_out="$(pm install -r "$apk_path" 2>&1)" || install_rc=$?
        if [ "$install_rc" -eq 127 ] && command -v cmd >/dev/null 2>&1; then
            log "WARN" "pm indisponivel, tentando 'cmd package install -r'..."
            install_rc=0
            install_out="$(cmd package install -r "$apk_path" 2>&1)" || install_rc=$?
        fi
    elif command -v cmd >/dev/null 2>&1; then
        install_out="$(cmd package install -r "$apk_path" 2>&1)" || install_rc=$?
    else
        die "Nem 'pm' nem 'cmd' foram encontrados no PATH"
    fi

    printf '%s\n' "$install_out"

    if [ "$install_rc" -ne 0 ]; then
        die "Falha na instalacao de $app_name (codigo $install_rc)"
    fi
    if printf '%s\n' "$install_out" | grep -iEq 'Failure|Exception|Error'; then
        die "Falha na instalacao de $app_name: erro reportado pelo gerenciador de pacotes"
    fi
    if ! printf '%s\n' "$install_out" | grep -q 'Success'; then
        die "Falha na instalacao de $app_name: resposta sem 'Success'"
    fi

    if command -v pm >/dev/null 2>&1; then
        pm path "$pkg_name" >/dev/null 2>&1 || die "Pacote $pkg_name nao encontrado apos instalacao de $app_name"
    else
        cmd package path "$pkg_name" >/dev/null 2>&1 || die "Pacote $pkg_name nao encontrado apos instalacao de $app_name"
    fi
    log "INFO" "$app_name instalado e confirmado ($pkg_name)"
}

check_haval_uid() {
    if ! command -v dumpsys >/dev/null 2>&1; then
        log "WARN" "dumpsys nao disponivel; nao foi possivel verificar o UID de $HAVAL_PACKAGE"
        return 0
    fi

    uid="$(
        dumpsys package "$HAVAL_PACKAGE" 2>/dev/null |
        grep 'userId=' |
        head -n 1 |
        cut -d= -f2 |
        cut -d' ' -f1 |
        tr -dc '0-9'
    )"

    if [ -z "$uid" ]; then
        log "WARN" "Nao foi possivel obter userId de $HAVAL_PACKAGE via dumpsys"
        return 0
    fi

    log "INFO" "UID instalado de $HAVAL_PACKAGE: $uid"
    if [ "$uid" -gt "$MAX_HAVAL_UID" ]; then
        die "UID invalido para $HAVAL_PACKAGE ($uid > $MAX_HAVAL_UID). O ForegroundService exige UID <= $MAX_HAVAL_UID para iniciar o Shizuku automaticamente. Se ja existia uma instalacao antiga com UID alto, execute 'pm uninstall $HAVAL_PACKAGE' antes de rodar este script novamente."
    fi
}

wait_for_fridaserver() {
    sleep 2
    attempt=0
    while [ "$attempt" -lt 10 ]; do
        if is_running "fridaserver"; then
            log "INFO" "fridaserver em execucao"
            return 0
        fi
        attempt=$((attempt + 1))
        sleep 1
    done
    die "fridaserver nao iniciou apos 12 segundos"
}

get_system_server_pid() {
    found_pid=""
    if command -v ps >/dev/null 2>&1 && command -v awk >/dev/null 2>&1; then
        found_pid="$(ps -A 2>/dev/null | awk '$NF == "system_server" && $2 ~ /^[0-9]+$/ {print $2; exit}')"
    fi
    if [ -z "$found_pid" ] && command -v pidof >/dev/null 2>&1; then
        system_pids="$(pidof system_server 2>/dev/null || true)"
        if [ -n "$system_pids" ]; then
            set -- $system_pids
            found_pid="$1"
        fi
    fi
    printf '%s\n' "$found_pid"
}

log_inject_diagnostics() {
    diag_pid="${1:-}"
    log "WARN" "--- Diagnostico de injecao ---"
    log "WARN" "id: $(id 2>/dev/null || echo 'indisponivel')"
    log "WARN" "getenforce: $(getenforce 2>/dev/null || echo 'indisponivel')"
    log "WARN" "pidof system_server: $(pidof system_server 2>/dev/null || echo 'nenhum')"
    if command -v ps >/dev/null 2>&1; then
        ps_line="$(ps -A 2>/dev/null | grep '[s]ystem_server' || true)"
        log "WARN" "ps system_server: ${ps_line:-nenhum}"
    fi
    if [ -n "$diag_pid" ]; then
        proc_info="$(ls -ld "/proc/$diag_pid" 2>/dev/null || echo 'ausente')"
        log "WARN" "/proc/$diag_pid: $proc_info"
    fi
    log "WARN" "--- Fim do diagnostico ---"
}

try_inject() {
    : > "$INJECT_LOG"
    ./fridainject "$@" -s system_server.js > "$INJECT_LOG" 2>&1 </dev/null &
    INJECT_PID="$!"
    log "INFO" "Injecao iniciada (./fridainject $* -s system_server.js, injector PID $INJECT_PID)"

    sleep "$INJECT_WAIT_SECONDS"
    if ! kill -0 "$INJECT_PID" 2>/dev/null; then
        log "ERR" "fridainject encerrou prematuramente. Saida:"
        cat "$INJECT_LOG" 2>/dev/null || true
        INJECT_PID=""
        return 1
    fi
    return 0
}

start_injection() {
    [ -x "./fridainject" ] || die "fridainject nao executavel"
    [ -f "./system_server.js" ] || die "system_server.js nao encontrado"

    SYSTEM_PID="$(get_system_server_pid)"
    [ -n "$SYSTEM_PID" ] || die "system_server nao encontrado"

    log "INFO" "Tentativa 1/3: injetando no system_server (PID $SYSTEM_PID)..."
    if try_inject -p "$SYSTEM_PID"; then
        return 0
    fi

    log "WARN" "Tentativa 1/3 falhou; aguardando 2s e tentando novamente com PID atualizado..."
    sleep 2
    SYSTEM_PID="$(get_system_server_pid)"
    if [ -n "$SYSTEM_PID" ]; then
        log "INFO" "Tentativa 2/3: injetando no system_server (PID $SYSTEM_PID)..."
        if try_inject -p "$SYSTEM_PID"; then
            return 0
        fi
    else
        log "WARN" "Tentativa 2/3: system_server nao encontrado via ps/pidof"
    fi

    log "WARN" "Tentativa 2/3 falhou; tentando fallback por nome (-n system_server)..."
    if try_inject -n system_server; then
        return 0
    fi

    log_inject_diagnostics "$SYSTEM_PID"
    die "Falha ao manter fridainject ativo no system_server"
}

main() {
    log "INFO" "Iniciando instalacao do Haval App Tool..."
    require_root

    cd "$WORK_DIR" || die "Falha ao acessar $WORK_DIR"
    IN_WORK_DIR=true

    # Interrompe instancias anteriores antes de atualizar arquivos (evita "Text file busy")
    # Mantem fridaserver/fridainject/system_server.js para reutilizacao se o SHA-256 bater
    stop_process "fridainject"
    stop_process "fridaserver"
    rm -f shizuku.apk haval.apk *.tmp "$INJECT_LOG"

    # Fase 1: Downloads
    log "INFO" "Fase 1: Downloads"
    raw_base="https://raw.githubusercontent.com/$HAVAL_REPO/$HAVAL_REF/app/src/main/res/raw"

    exp_fridaserver=""
    exp_fridainject=""
    exp_system_server_js=""
    if [ "$HAVAL_REPO" = "$DEFAULT_HAVAL_REPO" ] && [ "$HAVAL_REF" = "$DEFAULT_HAVAL_REF" ]; then
        exp_fridaserver="$SHA256_FRIDASERVER"
        exp_fridainject="$SHA256_FRIDAINJECT"
        exp_system_server_js="$SHA256_SYSTEM_SERVER_JS"
    fi

    shizuku_url="$SHIZUKU_APK_URL"
    if [ -z "$shizuku_url" ]; then
        shizuku_url="$(get_latest_release "$SHIZUKU_REPO")"
    fi

    haval_url="$HAVAL_APK_URL"
    if [ -z "$haval_url" ]; then
        haval_url="$(get_latest_release "$HAVAL_REPO")"
    fi

    download "$raw_base/fridaserver" "fridaserver" "fridaserver" "$exp_fridaserver"
    download "$raw_base/fridainject" "fridainject" "fridainject" "$exp_fridainject"
    download "$raw_base/system_server.js" "system_server.js" "system_server.js" "$exp_system_server_js"
    download "$shizuku_url" "shizuku.apk" "Shizuku APK"
    download "$haval_url" "haval.apk" "Haval APK"

    # Fase 2: Permissoes e SELinux
    log "INFO" "Fase 2: Permissoes e SELinux"
    chmod 755 fridaserver fridainject || die "Falha ao definir permissoes em fridaserver/fridainject"
    setenforce 0 2>/dev/null || true

    # Fase 3: Servicos e injecao
    log "INFO" "Fase 3: Servicos"
    [ -x "./fridaserver" ] || die "fridaserver nao executavel"
    setsid ./fridaserver >/dev/null 2>&1 </dev/null &
    wait_for_fridaserver

    start_injection

    # Fase 4: Instalacao dos aplicativos
    log "INFO" "Fase 4: Aplicativos"
    install_app "shizuku.apk" "Shizuku" "$SHIZUKU_PACKAGE"
    install_app "haval.apk" "Haval App" "$HAVAL_PACKAGE"
    check_haval_uid

    ROLLBACK_ENABLED=false
    log "INFO" "Instalacao concluida com sucesso!"
}

main "$@"
