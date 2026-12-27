#!/bin/sh

# Script de remocao para Haval App Tool (Haval H6 / GWM)
# Espelha as convencoes de install.sh e reverte artefatos e estados do app.
# Compativel com POSIX sh / Android mksh / toybox.

# Configuracoes (podem ser sobrescritas via variaveis de ambiente)
WORK_DIR="${WORK_DIR:-/data/local/tmp}"
REMOVE_SHIZUKU="${REMOVE_SHIZUKU:-true}"
CLEAN_WORK_DIR="${CLEAN_WORK_DIR:-true}"
RESTORE_OEM_STATE="${RESTORE_OEM_STATE:-true}"
REBOOT_AFTER="${REBOOT_AFTER:-false}"

SHIZUKU_PACKAGE="moe.shizuku.privileged.api"
HAVAL_PACKAGE="br.com.redesurftank.havalshisuku"

MOUNTS_FILE="${MOUNTS_FILE:-/proc/mounts}"
PREFS_FILE="${PREFS_FILE:-/data/user_de/0/$HAVAL_PACKAGE/shared_prefs/haval_prefs.xml}"

# Alvos de bind mount (AndroidAutoPatchManager.kt e CarPlayPatchManager.kt)
AA_VENDOR_SERVICE_PATH="/vendor/app/AndroidAutoService/AndroidAutoService.apk"
AA_VENDOR_APP_PATH="/vendor/app/AndroidAutoApp/AndroidAutoApp.apk"
AA_VENDOR_SERVICE_OAT="/vendor/app/AndroidAutoService/oat"
AA_VENDOR_APP_OAT="/vendor/app/AndroidAutoApp/oat"
AA_APP_PACKAGE="com.ts.androidauto.app"

CP_SYSTEM_APP_PATH="/system/app/TsCarPlayApp/TsCarPlayApp.apk"
CP_SYSTEM_SERVICE_PATH="/vendor/app/TsCarPlayService/TsCarPlayService.apk"
CP_SYSTEM_APP_OAT="/system/app/TsCarPlayApp/oat"
CP_SYSTEM_SERVICE_OAT="/vendor/app/TsCarPlayService/oat"

# Apps OEM que podem ter sido desabilitados/debloated pelo app
OEM_APPS="
com.beantechs.multidisplay
com.beantechs.hvac
com.beantechs.datatrackservice
com.neusoft.na.navigation
com.iflytek.cutefly.speechclient.hmi
com.beantechs.voiceclient
com.beantechs.weatherservice
"

# Estado interno
NEEDS_REBOOT=false
pkg_out=""
pkg_rc=0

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

check_pkg_manager() {
    if ! command -v pm >/dev/null 2>&1 && ! command -v cmd >/dev/null 2>&1; then
        die "Nem 'pm' nem 'cmd' foram encontrados no PATH"
    fi
}

is_running() {
    ir_name="$1"
    if command -v pidof >/dev/null 2>&1; then
        pidof "$ir_name" >/dev/null 2>&1 && return 0
    fi
    if command -v pgrep >/dev/null 2>&1; then
        pgrep "$ir_name" >/dev/null 2>&1 && return 0
    fi
    return 1
}

stop_process() {
    sp_name="$1"
    sp_did_kill=false

    if command -v pkill >/dev/null 2>&1; then
        pkill -f "$WORK_DIR/$sp_name" 2>/dev/null && sp_did_kill=true || true
        pkill "$sp_name" 2>/dev/null && sp_did_kill=true || true
    elif command -v pidof >/dev/null 2>&1; then
        sp_pids="$(pidof "$sp_name" 2>/dev/null || true)"
        if [ -n "$sp_pids" ]; then
            kill $sp_pids 2>/dev/null && sp_did_kill=true || true
        fi
    fi

    if [ "$sp_did_kill" = "true" ] || is_running "$sp_name"; then
        sleep 1
    fi

    if is_running "$sp_name"; then
        if command -v pkill >/dev/null 2>&1; then
            pkill -9 -f "$WORK_DIR/$sp_name" 2>/dev/null || true
            pkill -9 "$sp_name" 2>/dev/null || true
        elif command -v pidof >/dev/null 2>&1; then
            sp_pids="$(pidof "$sp_name" 2>/dev/null || true)"
            if [ -n "$sp_pids" ]; then
                kill -9 $sp_pids 2>/dev/null || true
            fi
        fi
        log "WARN" "Processo $sp_name finalizado com SIGKILL"
    fi
}

stop_pattern() {
    pat_str="$1"
    pat_label="$2"
    if ! command -v pkill >/dev/null 2>&1; then
        return 0
    fi
    pkill -f "$pat_str" 2>/dev/null || return 0
    sleep 1
    if command -v pgrep >/dev/null 2>&1 && pgrep -f "$pat_str" >/dev/null 2>&1; then
        pkill -9 -f "$pat_str" 2>/dev/null || true
    fi
    log "INFO" "Processo auxiliar encerrado: $pat_label"
}

run_pkg_cmd() {
    pkg_rc=0
    pkg_out=""

    if command -v pm >/dev/null 2>&1; then
        pkg_out="$(pm "$@" 2>&1)" || pkg_rc=$?
        if [ "$pkg_rc" -eq 127 ] && command -v cmd >/dev/null 2>&1; then
            log "WARN" "pm indisponivel, tentando 'cmd package $*'..."
            pkg_rc=0
            pkg_out="$(cmd package "$@" 2>&1)" || pkg_rc=$?
        fi
    elif command -v cmd >/dev/null 2>&1; then
        pkg_out="$(cmd package "$@" 2>&1)" || pkg_rc=$?
    else
        die "Nem 'pm' nem 'cmd' foram encontrados no PATH"
    fi
}

is_package_installed() {
    ip_pkg="$1"
    run_pkg_cmd path "$ip_pkg"
    if [ "$pkg_rc" -ne 0 ]; then
        return 1
    fi
    printf '%s\n' "$pkg_out" | grep -q '^package:'
}

package_in_list() {
    pil_flag="$1"
    pil_pkg="$2"
    run_pkg_cmd list packages "$pil_flag" "$pil_pkg"
    if [ "$pkg_rc" -ne 0 ]; then
        return 1
    fi
    printf '%s\n' "$pkg_out" | grep -qx "package:$pil_pkg"
}

is_mount_active() {
    im_target="$1"
    if [ ! -r "$MOUNTS_FILE" ]; then
        return 1
    fi
    if command -v awk >/dev/null 2>&1; then
        awk -v mp="$im_target" '$2 == mp { found=1 } END { exit !found }' "$MOUNTS_FILE"
        return $?
    fi
    grep -q " $im_target " "$MOUNTS_FILE"
}

unmount_target() {
    ut_path="$1"
    if is_mount_active "$ut_path"; then
        if umount -l "$ut_path" 2>/dev/null || umount "$ut_path" 2>/dev/null; then
            log "INFO" "Desmontado: $ut_path"
        else
            log "WARN" "Falha ao desmontar: $ut_path"
        fi
        return 0
    fi
    return 1
}

any_aa_mount_active() {
    is_mount_active "$AA_VENDOR_SERVICE_PATH" && return 0
    is_mount_active "$AA_VENDOR_APP_PATH" && return 0
    is_mount_active "$AA_VENDOR_SERVICE_OAT" && return 0
    is_mount_active "$AA_VENDOR_APP_OAT" && return 0
    return 1
}

any_carplay_mount_active() {
    is_mount_active "$CP_SYSTEM_APP_PATH" && return 0
    is_mount_active "$CP_SYSTEM_SERVICE_PATH" && return 0
    is_mount_active "$CP_SYSTEM_APP_OAT" && return 0
    is_mount_active "$CP_SYSTEM_SERVICE_OAT" && return 0
    return 1
}

stop_services_and_processes() {
    log "INFO" "Fase 1: Parando processos e servicos auxiliares"

    if command -v am >/dev/null 2>&1; then
        am force-stop "$HAVAL_PACKAGE" 2>/dev/null || true
        if [ "$REMOVE_SHIZUKU" = "true" ]; then
            am force-stop "$SHIZUKU_PACKAGE" 2>/dev/null || true
        fi
    fi

    if [ -f "$WORK_DIR/hotrouter.sh" ]; then
        log "INFO" "Executando teardown do hotrouter..."
        sh "$WORK_DIR/hotrouter.sh" stop >/dev/null 2>&1 || log "WARN" "hotrouter.sh stop retornou erro (seguindo)"
    fi

    stop_pattern "$WORK_DIR/[i]ptables_watchdog.sh" "iptables_watchdog.sh"
    stop_pattern "tail -f $WORK_DIR/[s]ystem_server.log" "tail system_server.log"
    stop_pattern "tail -f $WORK_DIR/[a]ccountservice_remote.log" "tail accountservice_remote.log"
    stop_pattern "tail -f $WORK_DIR/[c]ore.log" "tail core.log"

    stop_process "fridainject"
    stop_process "fridainjector"
    stop_process "fridaserver"

    if [ "$REMOVE_SHIZUKU" = "true" ]; then
        stop_process "shizuku_server"
    else
        log "INFO" "REMOVE_SHIZUKU=false: mantendo shizuku_server"
    fi
}

restore_stealth_hidden_apps() {
    if [ ! -r "$PREFS_FILE" ]; then
        return 0
    fi

    sh_raw="$(
        tr '\n' ' ' < "$PREFS_FILE" |
        sed -n 's/.*<string[^>]*name="stealthHiddenPackages"[^>]*>\([^<]*\)<\/string>.*/\1/p'
    )"

    if [ -z "$sh_raw" ]; then
        return 0
    fi

    log "INFO" "Restaurando icones registrados em stealthHiddenPackages..."
    sh_old_ifs="$IFS"
    IFS=","
    set -f
    for sh_entry in $sh_raw; do
        set +f
        IFS="$sh_old_ifs"
        sh_entry="$(printf '%s' "$sh_entry" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
        case "$sh_entry" in
            ""|"$HAVAL_PACKAGE"|"$HAVAL_PACKAGE/"*|"$SHIZUKU_PACKAGE"|"$SHIZUKU_PACKAGE/"*)
                IFS=","
                set -f
                continue
                ;;
        esac
        case "$sh_entry" in
            */*)
                run_pkg_cmd enable "$sh_entry"
                if [ "$pkg_rc" -eq 0 ]; then
                    log "INFO" "Icone restaurado: $sh_entry"
                else
                    log "WARN" "Falha ao reabilitar componente $sh_entry: $pkg_out"
                fi
                ;;
            *)
                run_pkg_cmd unhide "$sh_entry"
                if [ "$pkg_rc" -eq 0 ]; then
                    log "INFO" "Pacote reexibido: $sh_entry"
                else
                    log "WARN" "Falha ao reexibir pacote $sh_entry: $pkg_out"
                fi
                ;;
        esac
        IFS=","
        set -f
    done
    set +f
    IFS="$sh_old_ifs"
}

restore_oem_state() {
    if [ "$RESTORE_OEM_STATE" != "true" ]; then
        log "INFO" "Fase 2: RESTORE_OEM_STATE=false, pulando restauracao de estado OEM"
        return 0
    fi

    log "INFO" "Fase 2: Revertendo alteracoes no sistema e estado OEM"

    # Bind mounts do Android Auto (nao fazer force-stop em projectionservice)
    aa_did_unmount=false
    unmount_target "$AA_VENDOR_SERVICE_PATH" && aa_did_unmount=true || true
    unmount_target "$AA_VENDOR_APP_PATH" && aa_did_unmount=true || true
    unmount_target "$AA_VENDOR_SERVICE_OAT" && aa_did_unmount=true || true
    unmount_target "$AA_VENDOR_APP_OAT" && aa_did_unmount=true || true
    if [ "$aa_did_unmount" = "true" ]; then
        rm -f /data/dalvik-cache/arm64/*AndroidAutoApp* /data/dalvik-cache/arm64/*AndroidAutoService* 2>/dev/null || true
        if command -v am >/dev/null 2>&1; then
            am force-stop "$AA_APP_PACKAGE" 2>/dev/null || true
        fi
        NEEDS_REBOOT=true
    fi

    # Bind mounts do CarPlay (nao fazer force-stop em processos ativos do CarPlay)
    cp_did_unmount=false
    unmount_target "$CP_SYSTEM_APP_PATH" && cp_did_unmount=true || true
    unmount_target "$CP_SYSTEM_SERVICE_PATH" && cp_did_unmount=true || true
    unmount_target "$CP_SYSTEM_APP_OAT" && cp_did_unmount=true || true
    unmount_target "$CP_SYSTEM_SERVICE_OAT" && cp_did_unmount=true || true
    if [ "$cp_did_unmount" = "true" ]; then
        rm -f /data/dalvik-cache/arm/*TsCarPlay* /data/dalvik-cache/arm64/*TsCarPlay* 2>/dev/null || true
        NEEDS_REBOOT=true
    fi

    # Overscan da barra inferior
    if command -v wm >/dev/null 2>&1; then
        wm overscan 0,0,0,0 2>/dev/null || true
        log "INFO" "Overscan redefinido para 0,0,0,0"
    fi

    # Estado salvo em haval_prefs.xml (4G bloqueado e icones escondidos pelo Modo Concessionaria)
    if [ -r "$PREFS_FILE" ]; then
        if grep -qE 'name="mobileDataDisabledByApp"[^>]*value="true"' "$PREFS_FILE"; then
            if command -v svc >/dev/null 2>&1; then
                if svc data enable 2>/dev/null; then
                    log "INFO" "Dados moveis (4G) reabilitados (mobileDataDisabledByApp=true)"
                else
                    log "WARN" "Falha ao executar 'svc data enable'"
                fi
            else
                log "WARN" "Comando 'svc' indisponivel; nao foi possivel reabilitar o 4G"
            fi
        fi
        restore_stealth_hidden_apps
    fi

    # Reativar apps OEM desabilitados/debloated
    for oem_pkg in $OEM_APPS; do
        if package_in_list -e "$oem_pkg"; then
            continue
        fi
        if package_in_list -u "$oem_pkg" || package_in_list -d "$oem_pkg"; then
            log "INFO" "Restaurando app OEM: $oem_pkg"
            run_pkg_cmd install-existing --user 0 "$oem_pkg"
            if [ "$pkg_rc" -ne 0 ]; then
                run_pkg_cmd install-existing "$oem_pkg"
            fi
            run_pkg_cmd enable --user 0 "$oem_pkg"
            if [ "$pkg_rc" -ne 0 ]; then
                run_pkg_cmd enable "$oem_pkg"
            fi
            if package_in_list -e "$oem_pkg"; then
                log "INFO" "App OEM restaurado e habilitado: $oem_pkg"
            else
                log "WARN" "Nao foi possivel confirmar reabilitacao de $oem_pkg"
            fi
        fi
    done
}

uninstall_app() {
    ua_pkg="$1"
    ua_name="$2"

    if ! is_package_installed "$ua_pkg"; then
        log "INFO" "$ua_name ($ua_pkg) ja nao esta instalado"
        return 0
    fi

    log "INFO" "Desinstalando $ua_name ($ua_pkg)..."
    run_pkg_cmd uninstall "$ua_pkg"
    printf '%s\n' "$pkg_out"

    if [ "$pkg_rc" -ne 0 ]; then
        die "Falha ao desinstalar $ua_name (codigo $pkg_rc)"
    fi
    if printf '%s\n' "$pkg_out" | grep -iEq 'Failure|Exception|Error'; then
        die "Falha ao desinstalar $ua_name: erro reportado pelo gerenciador de pacotes"
    fi
    if ! printf '%s\n' "$pkg_out" | grep -q 'Success'; then
        die "Falha ao desinstalar $ua_name: resposta sem 'Success'"
    fi
    if is_package_installed "$ua_pkg"; then
        die "Pacote $ua_pkg ainda consta instalado apos desinstalacao"
    fi
    log "INFO" "$ua_name desinstalado com sucesso ($ua_pkg)"
}

uninstall_apps() {
    log "INFO" "Fase 3: Desinstalando aplicativos"
    uninstall_app "$HAVAL_PACKAGE" "Haval App"
    if [ "$REMOVE_SHIZUKU" = "true" ]; then
        uninstall_app "$SHIZUKU_PACKAGE" "Shizuku"
    else
        log "INFO" "REMOVE_SHIZUKU=false: mantendo Shizuku ($SHIZUKU_PACKAGE)"
    fi
}

remove_known_file() {
    rkf_path="$WORK_DIR/$1"
    if [ -e "$rkf_path" ] || [ -L "$rkf_path" ]; then
        rm -f "$rkf_path" || log "WARN" "Falha ao remover $rkf_path"
    fi
}

clean_work_dir() {
    if [ "$CLEAN_WORK_DIR" != "true" ]; then
        log "INFO" "Fase 4: CLEAN_WORK_DIR=false, mantendo arquivos em $WORK_DIR"
        return 0
    fi

    if [ ! -d "$WORK_DIR" ]; then
        log "INFO" "Fase 4: Diretorio $WORK_DIR nao existe; nada a limpar"
        return 0
    fi

    log "INFO" "Fase 4: Limpando arquivos conhecidos em $WORK_DIR"

    # Artefatos de install.sh
    for wk_file in \
        fridaserver fridaserver.tmp \
        fridainject fridainject.tmp \
        system_server.js system_server.js.tmp \
        fridainject.log \
        shizuku.apk shizuku.apk.tmp \
        haval.apk haval.apk.tmp \
        fridainjector \
        system_server.log \
        accountservice_remote.js accountservice_remote.log \
        core.js core.log \
        iptables_watchdog.sh \
        hotrouter.sh hotrouter.sh.tmp \
        hotrouter.pid hotrouter.state \
        hotrouter.log hotrouter.log.tmp \
        hotrouter.out hotrouter.ip_forward.original
    do
        remove_known_file "$wk_file"
    done

    # Diretorios de patch: remover apenas se nenhum bind mount estiver ativo
    if [ -d "$WORK_DIR/aa_patches" ]; then
        if any_aa_mount_active; then
            log "WARN" "Bind mount do Android Auto ainda ativo; preservando $WORK_DIR/aa_patches"
            NEEDS_REBOOT=true
        else
            rm -rf "$WORK_DIR/aa_patches" || log "WARN" "Falha ao remover $WORK_DIR/aa_patches"
        fi
    fi

    if [ -d "$WORK_DIR/carplay_patches" ]; then
        if any_carplay_mount_active; then
            log "WARN" "Bind mount do CarPlay ainda ativo; preservando $WORK_DIR/carplay_patches"
            NEEDS_REBOOT=true
        else
            rm -rf "$WORK_DIR/carplay_patches" || log "WARN" "Falha ao remover $WORK_DIR/carplay_patches"
        fi
    fi

    log "INFO" "Limpeza de $WORK_DIR concluida"
}

finalize() {
    log "INFO" "Fase 5: Finalizacao"
    log "INFO" "Remocao concluida com sucesso!"
    if [ "$NEEDS_REBOOT" = "true" ]; then
        log "WARN" "Bind mounts foram desmontados ou permaneceram ativos; reinicie a central para descarregar dex/hooks da memoria."
    else
        log "INFO" "Recomenda-se reiniciar a central multimidia (cambio em P, segure o botao de energia ~15s ou reinicie o veiculo) para limpar SELinux, hooks em memoria, regras de iptables_watchdog.sh e caches dex."
    fi

    if [ "$REBOOT_AFTER" = "true" ]; then
        log "WARN" "REBOOT_AFTER=true: reiniciando a central multimidia..."
        svc power reboot 2>/dev/null || reboot 2>/dev/null || die "Falha ao solicitar reinicio da central"
    fi
}

main() {
    log "INFO" "Iniciando remocao do Haval App Tool..."
    require_root
    check_pkg_manager

    stop_services_and_processes
    restore_oem_state
    uninstall_apps
    clean_work_dir
    finalize
}

main "$@"
