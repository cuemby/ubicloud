# frozen_string_literal: true

require_relative "../../common/lib/util"
require_relative "shared_ipv4_setup"
require "fileutils"
require "json"

class NftablesSetup
  CONF_DIR = "/etc/nftables.d"
  NFTABLES_CONF = "/etc/nftables.conf"
  INCLUDE = "include \"/etc/nftables.d/*.conf\""

  def initialize(argv)
    fail "expected two or three arguments, the blocked IPv4 ranges and the host IPv4 addresses as JSON arrays, and the shared IPv4 configuration as a JSON object, got #{argv.length}" unless argv.length.between?(2, 3)

    # The third is only passed if the VMs without a public IPv4 address share
    # the host's.
    @ip_ranges_to_block, @host_ip_addresses, @shared_ipv4_config = argv.map { |arg| JSON.parse(arg) }
  end

  def run
    FileUtils.mkdir_p(CONF_DIR)
    safe_write_to_file(File.join(CONF_DIR, "0.conf"), <<NFTABLES)
#!/usr/sbin/nft -f
table inet drop_unused_ip_packets;
delete table inet drop_unused_ip_packets;
table inet drop_unused_ip_packets {
  set allowed_ipv4_addresses {
    type ipv4_addr;
#{"elements = {#{@host_ip_addresses.join(",")}}" unless @host_ip_addresses.empty?}
  }

  set blocked_ipv4_addresses {
    type ipv4_addr;
    flags interval;
#{"elements = {#{@ip_ranges_to_block.join(",")}}" unless @ip_ranges_to_block.empty?}
  }

  chain prerouting {
    type filter hook prerouting priority 0; policy accept;
    ip daddr @allowed_ipv4_addresses accept
    ip daddr @blocked_ipv4_addresses drop
  }

  chain forward {
    type filter hook forward priority 0; policy accept;
    iifname "vetho*" ip daddr { 192.0.2.0/24, 198.51.100.0/24, 203.0.113.0/24, 198.18.0.0/15, 240.0.0.0/4 } counter drop
    iifname "vetho*" ip6 daddr { 2001:db8::/32, 3fff::/20 } counter drop
  }
}
NFTABLES

    File.open(NFTABLES_CONF, File::APPEND | File::RDWR) do |f|
      f.write("#{INCLUDE}\n") unless f.each_line.any? { |line| line.include?(INCLUDE) }
    end

    r "systemctl enable nftables"
    r "systemctl reload-or-restart nftables"

    SharedIpv4Setup.new.install(@shared_ipv4_config) if @shared_ipv4_config
  end
end
