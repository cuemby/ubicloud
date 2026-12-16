# frozen_string_literal: true

require_relative "../../common/lib/util"

class PostgresIngressSetup
  BINARY_PATH = "/usr/local/bin/postgres-ingress"
  CONFIG_PATH = "/etc/postgres-ingress/config.json"
  SERVICE_PATH = "/etc/systemd/system/postgres-ingress.service"

  SERVICE = <<~SERVICE
    [Unit]
    Description=Postgres ingress
    Wants=network-online.target
    After=network-online.target
    StartLimitIntervalSec=0

    [Service]
    Type=notify
    ExecStart=#{BINARY_PATH} -config #{CONFIG_PATH}
    ExecReload=/bin/kill -HUP $MAINPID
    Restart=always
    RestartSec=1
    LimitNOFILE=1048576
    DynamicUser=yes
    CapabilityBoundingSet=
    LockPersonality=yes
    MemoryDenyWriteExecute=yes
    NoNewPrivileges=yes
    PrivateDevices=yes
    ProtectClock=yes
    ProtectControlGroups=yes
    ProtectHome=yes
    ProtectHostname=yes
    ProtectKernelLogs=yes
    ProtectKernelModules=yes
    ProtectKernelTunables=yes
    ProtectSystem=strict
    RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
    RestrictNamespaces=yes
    RestrictRealtime=yes
    SystemCallArchitectures=native
    SystemCallFilter=@system-service

    [Install]
    WantedBy=multi-user.target
  SERVICE

  def install(url, sha256)
    download_path = "#{BINARY_PATH}.new"
    fail "Invalid SHA-256 digest" unless curl_file(url, download_path) == sha256
    r "chmod", "0755", download_path
    File.rename(download_path, BINARY_PATH)

    FileUtils.mkdir_p(File.dirname(CONFIG_PATH))
    safe_write_to_file(SERVICE_PATH, SERVICE)
    r "systemctl daemon-reload"
    # It is not running yet if there is no configuration.
    r "systemctl try-restart postgres-ingress"
  end

  def configure(config_json)
    new_path = "#{CONFIG_PATH}.new"
    safe_write_to_file(new_path, config_json)
    # A bad file would keep the program from starting again.
    r BINARY_PATH, "-check", "-config", new_path
    File.rename(new_path, CONFIG_PATH)

    r "systemctl enable postgres-ingress"
    # Keeps the open connections if it is running
    r "systemctl reload-or-restart postgres-ingress"
  end
end
