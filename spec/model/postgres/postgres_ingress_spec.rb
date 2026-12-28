# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe PostgresIngress do
  subject(:postgres_ingress) { create_postgres_ingress(address: "128.0.0.1") }

  let(:project) { Project.create(name: "test-project") }
  let(:location_id) { Location::HETZNER_FSN1_ID }
  let(:other_location_id) { Location::LEASEWEB_WDC02_ID }

  def create_database(**)
    private_subnet = Prog::Vnet::SubnetNexus.assemble(project.id, name: "pg-subnet-#{SecureRandom.hex(4)}", location_id:).subject
    database = create_postgres_resource(project:, location_id:)
    database.update(private_subnet_id: private_subnet.id, **)
    create_postgres_server(resource: database)
    database
  end

  def refresh_semaphores(database)
    Semaphore.where(strand_id: database.id, name: "refresh_dns_record").count
  end

  describe ".public_ipv4_addresses" do
    it "has the addresses of the healthy ingresses in the location" do
      expect(described_class.public_ipv4_addresses(location_id)).to eq []
      postgres_ingress
      expect(described_class.public_ipv4_addresses(location_id)).to eq []
      postgres_ingress.update(state: "healthy")
      create_postgres_ingress(address: "128.0.0.3", state: "healthy")
      create_postgres_ingress(address: "128.0.0.2", state: "unhealthy")
      create_postgres_ingress(address: "128.0.0.4", state: "draining")
      create_postgres_ingress(address: "128.0.0.5", state: "healthy", location_id: other_location_id)
      expect(described_class.public_ipv4_addresses(location_id)).to eq ["128.0.0.1", "128.0.0.3"]
    end

    it "has the addresses of the failed ingresses if none is healthy" do
      postgres_ingress.update(state: "unhealthy")
      create_postgres_ingress(address: "128.0.0.2", state: "unhealthy")
      create_postgres_ingress(address: "128.0.0.3", state: "draining")
      expect(described_class.public_ipv4_addresses(location_id)).to eq ["128.0.0.1", "128.0.0.2"]
    end

    it "has the configured addresses instead, only for their location and while it has an ingress" do
      allow(Config).to receive(:postgres_ingress_public_ipv4_addresses).and_return({location_id => ["203.0.113.1", "203.0.113.2"]})
      expect(described_class.public_ipv4_addresses(location_id)).to eq []
      postgres_ingress
      expect(described_class.public_ipv4_addresses(location_id)).to eq []

      create_postgres_ingress(address: "128.0.0.5", state: "healthy", location_id: other_location_id)
      %w[healthy unhealthy].each do |state|
        postgres_ingress.update(state:)
        expect(described_class.public_ipv4_addresses(location_id)).to eq ["203.0.113.1", "203.0.113.2"]
        expect(described_class.public_ipv4_addresses(other_location_id)).to eq ["128.0.0.5"]
      end
    end
  end

  it ".database_client_cidrs has the IPv6 addresses of VMs that were placed" do
    postgres_ingress.vm.update(ephemeral_net6: "2001:db8:1::/79")
    create_postgres_ingress(address: "128.0.0.2")
    create_postgres_ingress(address: "128.0.0.3", location_id: other_location_id).vm.update(ephemeral_net6: "2001:db8:2::/79")
    expect(described_class.database_client_cidrs(location_id)).to eq ["2001:db8:1::2/128"]
  end

  it "#change_state refreshes the databases of the location if the state changes" do
    database = create_database
    other = create_postgres_resource(project:, location_id: other_location_id)

    postgres_ingress.change_state("healthy")
    expect(postgres_ingress.reload.state).to eq "healthy"
    expect(refresh_semaphores(database)).to eq 1
    expect(refresh_semaphores(other)).to eq 0

    postgres_ingress.change_state("healthy")
    expect(refresh_semaphores(database)).to eq 1
  end

  describe "#config_json" do
    let(:config) { JSON.parse(postgres_ingress.config_json) }

    it "has the hostname, address and allowed networks of each database" do
      expect(Config).to receive(:postgres_service_hostname_v3).and_return("pg.example.com").at_least(:once)
      database = create_database(hostname_version: "v3")
      firewall = database.private_subnet.firewalls.first
      firewall.replace_firewall_rules([])
      other_firewall = Firewall.create(name: "other", project_id: project.id, location_id:)
      other_firewall.associate_with_private_subnet(database.private_subnet)
      firewall.add_firewall_rule(cidr: "192.0.2.0/24", port_range: 5432..5432)
      firewall.add_firewall_rule(cidr: "192.0.2.0/24", port_range: 6432..6432)
      firewall.add_firewall_rule(cidr: "198.51.100.1/32", port_range: 5000...5432)
      firewall.add_firewall_rule(cidr: "198.51.100.2/32", port_range: 5432..5432, protocol: "udp")
      firewall.add_firewall_rule(cidr: "2001:db8::/64", port_range: 5432..5432)
      other_firewall.add_firewall_rule(cidr: "192.0.2.0/24", port_range: 5432..5432)
      other_firewall.add_firewall_rule(cidr: "10.0.0.0/8", port_range: 0..65535)

      # Not in the location, and without a server
      create_postgres_server(resource: create_postgres_resource(project:, location_id: other_location_id))
      create_postgres_resource(project:, location_id:)

      expect(config).to eq(
        "max_connections_per_client" => 500,
        "peers" => [],
        "databases" => [{
          "id" => database.ubid,
          "hostname" => "#{database.name}.#{database.ubid}.pg.example.com",
          "address" => database.representative_server.vm.ip6_string,
          "allow" => {"5432" => ["10.0.0.0/8", "192.0.2.0/24"], "6432" => ["10.0.0.0/8", "192.0.2.0/24"]},
        }],
      )
    end

    it "has each hostname only once, as names of the oldest scheme are not unique" do
      create_database(hostname_version: "v1", name: "same")
      other_project = Project.create(name: "other-project")
      create_database(hostname_version: "v1", name: "same", project_id: other_project.id)
      expect(config["databases"].map { it["hostname"] }).to eq ["same.postgres.ubicloud.com"]
    end

    it "has the private addresses of the other ingresses in the location" do
      other = create_postgres_ingress(address: "128.0.0.2")
      create_postgres_ingress(address: "128.0.0.3", location_id: other_location_id)
      expect(config["peers"]).to eq [other.vm.private_ipv6_string]
    end
  end

  it "#config_changed? compares with the configuration that was applied last" do
    expect(postgres_ingress.config_changed?).to be true
    postgres_ingress.update(config_digest: Digest::SHA256.hexdigest(postgres_ingress.config_json))
    expect(postgres_ingress.config_changed?).to be false
    create_database
    expect(postgres_ingress.config_changed?).to be true
  end

  describe "#available?" do
    def answer_with(answer, port)
      ingress_socket, socket = UNIXSocket.pair
      ingress_socket.write(answer)
      expect(Socket).to receive(:tcp).with("128.0.0.1", port, connect_timeout: 3) do |&block|
        block.call(socket)
      ensure
        expect(ingress_socket.read_nonblock(100)).to eq "\x00\x00\x00\x08\x04\xD2\x16\x2F".b
        socket.close
        ingress_socket.close
      end
    end

    it "is true if the ingress accepts TLS on each port" do
      answer_with("S", 5432)
      answer_with("S", 6432)
      expect(postgres_ingress.available?).to be true
    end

    it "is false if the ingress gives another answer" do
      answer_with("N", 5432)
      expect(postgres_ingress.available?).to be false
    end

    it "is false if the ingress does not answer" do
      socket = instance_double(Socket, write: 8)
      expect(socket).to receive(:wait_readable).with(3).and_return(nil)
      expect(Socket).to receive(:tcp).and_yield(socket)
      expect(postgres_ingress.available?).to be false
    end

    it "is false if the connection fails" do
      [Errno::ECONNREFUSED, EOFError, IO::TimeoutError].each do |error|
        expect(Socket).to receive(:tcp).and_raise(error)
        expect(postgres_ingress.available?).to be false
      end
    end
  end

  describe "#check_pulse" do
    let(:session) { postgres_ingress.init_health_monitor_session }

    it "is up if the ingress is available" do
      expect(postgres_ingress).to receive(:available?).and_return(true)
      expect(postgres_ingress.check_pulse(session:, previous_pulse: {})[:reading]).to eq "up"
      expect(postgres_ingress.checkup_set?).to be false
    end

    it "asks for a checkup once, after three failures" do
      expect(postgres_ingress).to receive(:available?).and_return(false).at_least(:once)
      Strand.create_with_id(postgres_ingress, prog: "Postgres::PostgresIngressNexus", label: "wait")
      pulse = {}
      checkups = Array.new(4) do
        pulse = postgres_ingress.check_pulse(session:, previous_pulse: pulse)
        postgres_ingress.semaphores_dataset.where(name: "checkup").count
      end
      expect(pulse[:reading]).to eq "down"
      expect(checkups).to eq [0, 0, 1, 1]
    end
  end
end
