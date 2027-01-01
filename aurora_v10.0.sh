    if [[ ! -s "$ROOT/etc/pacman.conf" ]]; then
        cp "$CONF" "$ROOT/etc/pacman.conf"
    fi
    ensure_multilib "$ROOT/etc/pacman.conf"
    update_target_repositories

    install_required_desktop

    configure_target
    configure_snapshots_mount
    if ! stage_done bootloader; then write_boot_entries; fi
    if ! stage_done initial-backup; then create_initial_backup; fi
    verify_core

    run_postinstall

    say 'Возобновление Aurora завершено'
    echo 'Разметка и форматирование диска не выполнялись.'
    echo 'Основная система проверена; необязательные пакеты можно повторить позднее.'
}

run_check() {
    package_groups
    check_secure_boot
    network_preflight || die 'Проверка сети не пройдена.'
    say 'Проверка пакетов в репозиториях'
    preflight_required_packages
    echo 'Live ISO, сеть и обязательные пакеты проверены. Диск не изменялся.'
}

main() {
    local mode="${1:---help}"
    case "$mode" in
        --help|-h) usage; return 0 ;;
        --plan) show_plan; return 0 ;;
        --check|--install|--resume) [[ $# == 1 ]] || die 'Лишние аргументы.' ;;
        *) usage; exit 2 ;;
    esac

    require_live_iso
    SCRIPT_FILE=$(readlink -f -- "${BASH_SOURCE[0]}")
    [[ -s $SCRIPT_FILE ]] || die 'Не удалось прочитать файл установщика.'
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap on_error ERR
    setfont cyr-sun16 2>/dev/null || true
    loadkeys us 2>/dev/null || true

    prepare_work
    if [[ $mode == --check ]]; then
        run_check
        return 0
    fi

    if [[ $mode == --install ]]; then
        run_install
    else
        run_resume
    fi
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
