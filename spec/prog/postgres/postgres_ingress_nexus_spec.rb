# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Prog::Postgres::PostgresIngressNexus do
  subject(:nx) { described_class.new(postgres_ingress.strand) }

  let(:project) { Project.create(name: "ingress-service-project") }
  let(:location_id) { Location::HETZNER_FSN1_ID }
  let(:sshable) { nx.vm.sshable }
  let(:database) { create_postgres_resource(project:, location_id:) }
  let(:postgres_ingress) {
    ingress = create_postgres_ingress(address: "128.0.0.1")
    Strand.create_with_id(ingress, prog: "Postgres::PostgresIngressNexus", label: "start")
    ingress
  }

  def semaphore_set?(resource, name)
    !Semaphore.where(strand_id: resource.id, name:).empty?
  end

  def expect_availability(available)
    expect(nx.postgres_ingress).to receive(:available?).and_return(available)
  end

  def apply_config
    postgres_ingress.update(config_digest: Digest::SHA256.hexdigest(postgres_ingress.config_json))
  end

  def expect_configure
    expect(sshable).to receive(:_cmd).with("sudo postgres_ingress/bin/configure", stdin: postgres_ingress.config_json, log: :on_error)
  end

  def expect_upgrade(label)
    nx.incr_upgrade
    expect { nx.public_send(label) }.to hop("install")
    expect(semaphore_set?(postgres_ingress, "upgrade")).to be false
    expect(nx.strand.stack[0]).to include("deadline_target" => "wait")
  end

  describe ".assemble" do
    let(:vm_host) { create_vm_host(shared_ipv4_enabled: true) }

    before do
      allow(Config).to receive_messages(
        postgres_ingress_service_project_id: project.id,
        postgres_ingress_binary_url: "https://example.com/postgres-ingress",
        postgres_ingress_binary_sha256: "0" * 64,
        control_plane_outbound_cidrs: ["1.2.3.4/32"],
      )
    end

    it "requires the settings" do
      expect(Config).to receive(:postgres_ingress_binary_sha256).and_return(nil)
      expect { described_class.assemble(vm_host.id) }.to raise_error RuntimeError, "No binary configured"
      expect(Config).to receive(:postgres_ingress_binary_url).and_return(nil)
      expect { described_class.assemble(vm_host.id) }.to raise_error RuntimeError, "No binary configured"
      expect(Config).to receive(:postgres_ingress_service_project_id).and_return(nil)
      expect { described_class.assemble(vm_host.id) }.to raise_error RuntimeError, "No existing project"
    end

    it "requires a host that shares its address" do
      expect { described_class.assemble(nil) }.to raise_error RuntimeError, "No existing host"
      vm_host.update(shared_ipv4_enabled: false)
      expect { described_class.assemble(vm_host.id) }.to raise_error RuntimeError, "Host does not share its IPv4 address"
    end

    it "creates a VM without an IPv4 address on the host" do
      strand = described_class.assemble(vm_host.id)
      ingress = strand.subject
      expect(strand.label).to eq "start"
      expect(ingress.state).to eq "new"
      expect(ingress.vm_host).to eq vm_host
      vm = ingress.vm
      expect(vm.project_id).to eq project.id
      expect(vm.ip4_enabled).to be false
      expect(vm.arch).to eq vm_host.arch
      expect(vm.display_size).to eq "burstable-2"
      expect(vm.strand.stack[0]["force_host_id"]).to eq vm_host.id
    end

    it "shares a subnet between the ingresses of a location" do
      first, second = Array.new(2) { described_class.assemble(create_vm_host(shared_ipv4_enabled: true).id).subject.vm }
      private_subnet = first.private_subnets.first
      expect(second.private_subnets.map(&:id)).to eq [private_subnet.id]
      expect(private_subnet.name).to eq "postgres-ingress-eu-central-h1"
      rules = first.firewall_rules.map { [it.cidr.to_s, it.display_port_range, it.protocol] }
      expect(rules).to contain_exactly(
        ["1.2.3.4/32", "22", "tcp"],
        ["0.0.0.0/0", "5432", "tcp"],
        ["0.0.0.0/0", "6432", "tcp"],
        [private_subnet.net6.to_s, "5434", "tcp"],
      )
    end
  end

  describe "#before_run" do
    it "hops to destroy when needed" do
      nx.incr_destroy
      expect { nx.before_run }.to hop("destroy")
    end

    it "does nothing if it is not set, or already being destroyed" do
      expect { nx.before_run }.not_to raise_error
      nx.incr_destroy
      %w[destroy wait_dns_removal].each do |label|
        nx.strand.update(label:)
        expect { nx.before_run }.not_to raise_error
      end
    end
  end

  describe "#start" do
    it "waits for the VM" do
      nx.vm.strand.update(label: "start")
      expect { nx.start }.to nap(5)
      nx.vm.strand.update(label: "wait")
      expect { nx.start }.to hop("bootstrap_rhizome")
    end
  end

  describe "#bootstrap_rhizome" do
    it "installs the scripts" do
      expect { nx.bootstrap_rhizome }.to hop("wait_bootstrap_rhizome")
      child = nx.strand.children.first
      expect(child.prog).to eq "BootstrapRhizome"
      expect(child.stack[0]).to include("target_folder" => "postgres_ingress", "subject_id" => nx.vm.id, "user" => "ubi")
    end

    it "is followed by the program" do
      expect { nx.wait_bootstrap_rhizome }.to hop("install")
    end
  end

  describe "#install" do
    it "starts the installation" do
      expect(Config).to receive_messages(postgres_ingress_binary_url: "https://example.com/i", postgres_ingress_binary_sha256: "ab")
      %w[NotStarted Failed].each do |state|
        expect(sshable).to receive(:d_check).with("install_postgres_ingress").and_return(state)
        expect(sshable).to receive(:d_run).with("install_postgres_ingress", "sudo", "postgres_ingress/bin/install", "https://example.com/i", "ab")
        expect { nx.install }.to nap(5)
      end
    end

    it "waits for it and then configures the program" do
      expect(sshable).to receive(:d_check).and_return("InProgress")
      expect { nx.install }.to nap(5)
      expect(sshable).to receive(:d_check).and_return("Succeeded")
      expect(sshable).to receive(:d_clean).with("install_postgres_ingress")
      expect { nx.install }.to hop("configure")
    end

    it "takes an ingress that failed out of DNS before it continues" do
      database
      apply_config
      postgres_ingress.update(state: "healthy")
      nx.incr_checkup
      expect_availability(false)
      expect { nx.install }.to nap(0)
      expect(postgres_ingress.reload.state).to eq "unhealthy"
      expect(semaphore_set?(database, "refresh_dns_record")).to be true
      expect(semaphore_set?(postgres_ingress, "checkup")).to be true

      expect(sshable).to receive(:d_check).and_return("Failed")
      expect(sshable).to receive(:d_run)
      expect { nx.install }.to nap(5)
    end

    it "applies a changed configuration if the old version may still be running" do
      postgres_ingress.update(state: "healthy")
      expect(sshable).to receive(:d_check).and_return("Failed")
      expect_configure
      expect(sshable).to receive(:d_run)
      expect { nx.install }.to nap(5)
      expect(postgres_ingress.reload.config_changed?).to be false
    end

    it "keeps an ingress that works in DNS" do
      postgres_ingress.update(state: "healthy")
      nx.incr_checkup
      expect_availability(true)
      expect(sshable).to receive(:d_check).and_return("InProgress")
      expect { nx.install }.to nap(5)
      expect(postgres_ingress.reload.state).to eq "healthy"
    end

    it "does not put an ingress into DNS that was never ready" do
      nx.incr_checkup
      expect(sshable).to receive(:d_check).and_return("InProgress")
      expect { nx.install }.to nap(5)
      expect(postgres_ingress.reload.state).to eq "new"
    end
  end

  describe "#configure" do
    it "applies the configuration and remembers it" do
      expect_configure
      expect { nx.configure }.to hop("forward_ports")
      expect(postgres_ingress.reload.config_changed?).to be false
    end

    it "hops to wait if the ingress is already in use" do
      postgres_ingress.update(state: "healthy")
      nx.incr_checkup
      expect_availability(true)
      expect(sshable).to receive(:_cmd)
      expect { nx.configure }.to hop("wait")
    end

    it "does not keep trying to connect to an ingress that failed" do
      postgres_ingress.update(state: "healthy")
      nx.incr_checkup
      expect_availability(false)
      expect { nx.configure }.to hop("unavailable")
    end

    it "installs a new version if asked to" do
      expect_upgrade(:configure)
    end
  end

  it "#forward_ports forwards the ports and lets the ingress connect to the databases" do
    database
    expect { nx.forward_ports }.to hop("wait_available")
    expect(postgres_ingress.vm_host.port_forwards.map { [it.protocol, it.host_port, it.vm_id] }).to eq [
      ["tcp", 5432, postgres_ingress.vm_id],
      ["tcp", 6432, postgres_ingress.vm_id],
    ]
    expect(semaphore_set?(database, "refresh_dns_record")).to be true
    expect(postgres_ingress.reload.state).to eq "new"

    expect { nx.forward_ports }.to hop("wait_available")
    expect(postgres_ingress.vm_host.port_forwards_dataset.count).to eq 2
  end

  describe "#wait_available" do
    it "waits until clients can connect" do
      expect_availability(false)
      expect { nx.wait_available }.to nap(5)
      expect_availability(true)
      expect { nx.wait_available }.to hop("wait")
    end

    it "installs a new version if asked to" do
      expect_upgrade(:wait_available)
    end
  end

  describe "#wait" do
    it "puts the ingress into DNS" do
      database
      apply_config
      nx.incr_reconfigure
      expect { nx.wait }.to nap(10)
      expect(postgres_ingress.reload.state).to eq "healthy"
      expect(semaphore_set?(database, "refresh_dns_record")).to be true
      expect(semaphore_set?(postgres_ingress, "reconfigure")).to be false
    end

    it "applies a changed configuration before that" do
      expect { nx.wait }.to hop("configure")
      expect(postgres_ingress.reload.state).to eq "new"
    end

    it "hops to unavailable if the checkup fails" do
      nx.incr_checkup
      expect_availability(false)
      expect { nx.wait }.to hop("unavailable")
    end

    it "continues if the checkup succeeds" do
      apply_config
      nx.incr_checkup
      expect_availability(true)
      expect { nx.wait }.to nap(10)
      expect(semaphore_set?(postgres_ingress, "checkup")).to be false
    end

    it "installs a new version if asked to" do
      expect_upgrade(:wait)
    end
  end

  describe "#unavailable" do
    before do
      database
      postgres_ingress.update(state: "healthy")
      nx.incr_checkup
    end

    it "takes the ingress out of DNS until it is available again" do
      apply_config
      expect { nx.unavailable }.to nap(0)
      expect(postgres_ingress.reload.state).to eq "unhealthy"
      expect(semaphore_set?(database, "refresh_dns_record")).to be true

      expect_availability(false)
      expect { nx.unavailable }.to nap(5)
      expect(semaphore_set?(postgres_ingress, "checkup")).to be true

      expect_availability(true)
      expect { nx.unavailable }.to hop("wait")
      expect(semaphore_set?(postgres_ingress, "checkup")).to be false
    end

    it "applies a changed configuration, as some clients may still get through" do
      postgres_ingress.update(state: "unhealthy")
      expect_availability(false)
      expect_configure
      expect { nx.unavailable }.to nap(5)
      expect(postgres_ingress.reload.config_changed?).to be false
    end

    it "keeps waiting if the configuration can't be applied" do
      postgres_ingress.update(state: "unhealthy")
      [Errno::EHOSTUNREACH.new, Sshable::SshError.new("configure", "", "", 1, nil), Net::SSH::AuthenticationFailed.new].each do |error|
        expect_availability(false)
        expect(sshable).to receive(:_cmd).and_raise(error)
        expect(Clog).to receive(:emit).with("Postgres ingress configuration failed", instance_of(Hash)).and_call_original
        expect { nx.unavailable }.to nap(5)
      end
      expect(postgres_ingress.reload.state).to eq "unhealthy"
      expect(postgres_ingress.config_changed?).to be true
    end

    it "installs a new version if asked to" do
      postgres_ingress.update(state: "unhealthy")
      expect_upgrade(:unavailable)
    end
  end

  describe "#destroy" do
    it "takes the ingress out of DNS and waits before it destroys the VM" do
      database
      postgres_ingress.update(state: "healthy")
      vm = postgres_ingress.vm
      child = Strand.create(parent_id: nx.strand.id, prog: "BootstrapRhizome", label: "start", stack: [{}], lease: Time.now + 10)

      expect { nx.destroy }.to hop("wait_dns_removal")
      expect(postgres_ingress.reload.state).to eq "draining"
      expect(semaphore_set?(child, "destroy")).to be true
      expect(semaphore_set?(database, "refresh_dns_record")).to be true
      Semaphore.where(strand_id: database.id).destroy

      expect { nx.wait_dns_removal }.to nap(5)
      Semaphore.where(strand_id: child.id).destroy
      child.destroy
      expect { nx.wait_dns_removal }.to nap
      expect(semaphore_set?(vm, "destroy")).to be false

      refresh_frame(nx, new_values: {"left_dns_at" => Time.now.to_i - 60})
      expect { nx.wait_dns_removal }.to exit({"msg" => "postgres ingress destroyed"})
      expect(postgres_ingress.exists?).to be false
      expect(semaphore_set?(vm, "destroy")).to be true
      expect(semaphore_set?(database, "refresh_dns_record")).to be true
    end
  end
end
