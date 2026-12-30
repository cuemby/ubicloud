# frozen_string_literal: true

RSpec.describe Prog::Vnet::LoadBalancerNexus do
  subject(:nx) {
    described_class.new(st)
  }

  let(:st) {
    cert = Prog::Vnet::CertNexus.assemble("test-host-name", dns_zone.id).subject
    lb = described_class.assemble(ps.id, name: "test-lb", src_port: 80, dst_port: 8080, health_check_protocol: "https", cert_enabled: true, hostname_version:).subject
    lb.add_cert(cert)
    lb.strand
  }
  let(:ps) {
    prj = Project.create(name: "test-prj")
    Prog::Vnet::SubnetNexus.assemble(prj.id, name: "test-ps").subject
  }
  let(:dns_zone) {
    dz = DnsZone.create(project_id: ps.project_id, name: "lb#{2 if hostname_version == 2}.ubicloud.com")
    Strand.create_with_id(dz, prog: "DnsZone::DnsZoneNexus", label: "wait")
    dz
  }
  let(:hostname_version) { 2 }

  def set_hostname_version(hostname_version)
    define_singleton_method(:hostname_version) { 1 } if hostname_version == 1
  end

  before do
    allow(Config).to receive_messages(
      load_balancer_service_hostname: "lb.ubicloud.com",
      load_balancer_service_hostname_v2: "lb2.ubicloud.com",
      load_balancer_service_project_id: ps.project_id,
    )
  end

  def create_vm_with_ips(name:, private_ipv4:, private_ipv6:, public_ipv4: nil, public_ipv6: nil)
    nic = Prog::Vnet::NicNexus.assemble(ps.id, name: "#{name}-nic", ipv4_addr: private_ipv4, ipv6_addr: private_ipv6).subject
    vm = Prog::Vm::Nexus.assemble("pub key", ps.project_id, name:, private_subnet_id: ps.id, nic_id: nic.id).subject
    vm.update(ephemeral_net6: public_ipv6) if public_ipv6
    add_ipv4_to_vm(vm, public_ipv4) if public_ipv4
    vm
  end

  def add_lb_vm(stack: nil, **vm_args)
    nx.load_balancer.update(stack:) if stack
    vm = create_vm_with_ips(**vm_args)
    nx.load_balancer.add_vm(vm)
    vm
  end

  describe ".assemble" do
    it "fails if private subnet does not exist" do
      expect {
        described_class.assemble("0a9a166c-e7e7-4447-ab29-7ea442b5bb0e")
      }.to raise_error RuntimeError, "Given subnet doesn't exist with the id 0a9a166c-e7e7-4447-ab29-7ea442b5bb0e"
    end

    it "creates a new load balancer with hostname_version 1" do
      lb = described_class.assemble(ps.id, name: "test-lb2", src_port: 80, dst_port: 8080, hostname_version: 1).subject
      expect(LoadBalancer.count).to eq 1
      expect(lb.project).to eq ps.project
      expect(lb.hostname).to eq "test-lb2.#{ps.ubid[-5...]}.lb.ubicloud.com"
      expect(lb.hostname_version).to eq 1
    end

    it "creates a new load balancer with hostname_version 2" do
      lb = described_class.assemble(ps.id, name: "test-lb2", src_port: 80, dst_port: 8080, hostname_version: 2).subject
      expect(LoadBalancer.count).to eq 1
      expect(lb.project).to eq ps.project
      expect(lb.hostname).to eq "test-lb2.#{lb.ubid}.lb2.ubicloud.com"
      expect(lb.hostname_version).to eq 2
    end

    it "uses presigned cert if available for hostname version 2 and cert enabled" do
      st = Strand.create_with_id(Prog::Vnet::MaintainPresignedLoadBalancerCerts::STRAND_ID, prog: "Vnet::MaintainPresignedLoadBalancerCerts", label: "wait", schedule: Time.now - 100)
      load_balancer_id = LoadBalancer.generate_uuid
      cert = Cert.create(hostname: "*.#{UBID.to_ubid(load_balancer_id)}.lb2.ubicloud.com")
      DB[:presigned_load_balancer_cert].insert(load_balancer_id:, cert_id: cert.id)
      lb = described_class.assemble(ps.id, name: "test-lb2", src_port: 80, dst_port: 8080, hostname_version: 2, cert_enabled: true).subject
      expect(LoadBalancer.count).to eq 1
      expect(lb.id).to eq load_balancer_id
      expect(lb.project).to eq ps.project
      expect(lb.hostname).to eq "test-lb2.#{UBID.to_ubid(load_balancer_id)}.lb2.ubicloud.com"
      expect(lb.hostname_version).to eq 2
      expect(DB[:presigned_load_balancer_cert].count).to eq 0
      expect(DB[:certs_load_balancers].where(load_balancer_id:, cert_id: cert.id).count).to eq 1
      expect(st.reload.schedule).to be_within(5).of(Time.now)
    end

    it "handles case where presigned cert isn't available for hostname version 2 and cert enabled" do
      lb = described_class.assemble(ps.id, name: "test-lb2", src_port: 80, dst_port: 8080, hostname_version: 2, cert_enabled: true).subject
      expect(LoadBalancer.count).to eq 1
      expect(lb.project).to eq ps.project
      expect(lb.hostname).to eq "test-lb2.#{lb.ubid}.lb2.ubicloud.com"
      expect(lb.hostname_version).to eq 2
      expect(DB[:certs_load_balancers].count).to eq 0
    end

    it "creates a new load balancer with custom hostname" do
      dz = DnsZone.create(project_id: ps.project_id, name: "custom.ubicloud.com")
      lb = described_class.assemble(ps.id, name: "test-lb2", src_port: 80, dst_port: 8080, custom_hostname_prefix: "test-custom-hostname", custom_hostname_dns_zone_id: dz.id).subject
      expect(LoadBalancer.count).to eq 1
      expect(lb.project).to eq ps.project
      expect(lb.hostname).to eq "test-custom-hostname.custom.ubicloud.com"
    end
  end

  describe "#wait" do
    it "naps for 1 day if nothing to do" do
      expect(nx.load_balancer).to receive(:need_certificates?).and_return(false)
      expect { nx.wait }.to nap(86400)
    end

    it "hops to update vm load balancers" do
      expect(nx.load_balancer).to receive(:need_certificates?).and_return(false)
      expect(nx).to receive(:when_update_load_balancer_set?).and_yield
      expect { nx.wait }.to hop("update_vm_load_balancers")
    end

    it "rewrites dns records" do
      expect(nx.load_balancer).to receive(:need_certificates?).and_return(false)
      expect(nx).to receive(:when_rewrite_dns_records_set?).and_yield
      expect { nx.wait }.to hop("rewrite_dns_records")
    end

    it "creates new cert if refresh_cert semaphore is set" do
      nx.load_balancer.incr_refresh_cert
      expect { nx.wait }.to hop("create_new_cert")
    end

    it "creates new cert if needed" do
      expect(nx.load_balancer).to receive(:need_certificates?).and_return(true)
      expect { nx.wait }.to hop("create_new_cert")
    end

    it "does not create new cert if a cert is being provisioned, even if refresh_cert is set" do
      cert = Cert.create(hostname: nx.load_balancer.hostname)
      refresh_frame(nx, new_values: {"cert" => cert.id})
      nx.load_balancer.incr_refresh_cert
      expect(nx.load_balancer.need_certificates?).to be true
      expect { nx.wait }.to nap(86400)
      expect(st.stack[0]["cert"]).to eq cert.id
      expect(nx.load_balancer.refresh_cert_set?(cached: false)).to be true
    end

    it "handles other semaphores while a cert is being provisioned" do
      cert = Cert.create(hostname: nx.load_balancer.hostname)
      refresh_frame(nx, new_values: {"cert" => cert.id})
      nx.incr_update_load_balancer
      expect { nx.wait }.to hop("update_vm_load_balancers")
    end

    it "clears cert in frame and creates new cert if cert being provisioned no longer exists" do
      refresh_frame(nx, new_values: {"cert" => Cert.generate_uuid})
      expect { nx.wait }.to hop("create_new_cert")
      expect(st.stack[0]["cert"]).to be_nil
    end

    it "reshares certificate and hops to wait_cert_broadcast if cert being provisioned is renewed" do
      vm = Prog::Vm::Nexus.assemble("pub key", ps.project_id, name: "testvm", private_subnet_id: ps.id).subject
      nx.load_balancer.add_vm(vm)
      cert = Cert.create(hostname: nx.load_balancer.hostname, cert: "a")
      refresh_frame(nx, new_values: {"cert" => cert.id})
      nx.incr_cert_renewed
      expect { nx.wait }.to hop("wait_cert_broadcast")
      expect(Strand.where(prog: "Vnet::CertServer", label: "reshare_certificate").count).to eq 1
    end
  end

  describe "#create_new_cert" do
    [1, 2].each do |hostname_version|
      it "creates a new cert with hostname_version #{hostname_version}" do
        set_hostname_version(hostname_version)
        cert_ds = Cert.where(hostname: st.subject.cert_hostname, private_hostname: st.subject.cert_private_hostname)
        nx.incr_refresh_cert
        expect { nx.create_new_cert }.to hop("wait")
          .and change { Strand.where(prog: "Vnet::CertNexus").count }.from(1).to(2)
          .and change { cert_ds.count }.from(0).to(1)
          .and change { nx.load_balancer.certs.count }.from(1).to(2)
        expect(st.stack[0]["cert"]).to eq cert_ds.first.id
        cert_frame = cert_ds.first.strand.stack[0]
        expect(cert_frame["waiting_strand_id"]).to eq st.id
        expect(cert_frame["wakeup_semaphore"]).to eq "cert_renewed"
        expect(cert_frame["remaining_auto_restarts"]).to eq 100
        expect(nx.load_balancer.refresh_cert_set?(cached: false)).to be false
      end
    end

    it "creates a cert without dns zone in development" do
      expect(Config).to receive(:development?).at_least(:once).and_return(true)
      expect(Config).to receive(:load_balancer_service_project_id).and_return("00000000-0000-0000-0000-000000000000")
      expect { nx.create_new_cert }.to hop("wait")
      expect(Strand.where(prog: "Vnet::CertNexus").count).to eq 2
      expect(nx.load_balancer.certs.count).to eq 2
    end
  end

  describe "#wait_cert_broadcast" do
    it "naps for 1 second if not all children are done" do
      vm = Prog::Vm::Nexus.assemble("pub key", ps.project_id, name: "testvm", private_subnet_id: ps.id).subject
      vm.update(vm_host_id: create_vm_host.id)
      nx.load_balancer.add_vm(vm)
      expect { nx.wait_cert_broadcast }.to nap(1)
    end

    it "decrements cert_renewed if cert_renewed is set" do
      nx.incr_cert_renewed
      nx.incr_refresh_cert
      expect(nx).to receive(:reap).and_yield
      expect { nx.wait_cert_broadcast }.to hop("wait")
      expect(nx.load_balancer.cert_renewed_set?(cached: false)).to be false
    end

    it "hops to wait if all children are done and no certs to remove and there is no active cert" do
      expect(nx).to receive(:reap).and_yield
      expect { nx.wait_cert_broadcast }.to hop("wait")
    end

    it "hops to wait if all children are done and no certs to remove and there is an active cert" do
      expect(nx).to receive(:reap).and_yield
      active_cert = Prog::Vnet::CertNexus.assemble("active-cert", dns_zone.id).subject
      expect(nx.load_balancer).to receive(:active_cert).and_return(active_cert)
      expect { nx.wait_cert_broadcast }.to hop("wait")
    end

    it "removes certs if all children are done and there are certs to remove" do
      cert_to_remove = Prog::Vnet::CertNexus.assemble("cert-to-remove", dns_zone.id).subject
      cert_to_remove.update(created_at: Time.now - 60 * 60 * 24 * 30 * 4)
      active_cert = Prog::Vnet::CertNexus.assemble("active-cert", dns_zone.id).subject
      expect(nx.load_balancer).to receive(:active_cert).and_return(active_cert)
      nx.load_balancer.add_cert(cert_to_remove)
      nx.load_balancer.add_cert(active_cert)

      expect(nx).to receive(:reap).and_yield

      expect { nx.wait_cert_broadcast }.to hop("wait")
        .and change { cert_to_remove.strand.semaphores_dataset.where(name: "destroy").count }.from(0).to(1)
      expect(nx.load_balancer.reload.certs.count).to eq 1
      expect(st.stack[0].fetch("cert")).to be_nil
    end
  end

  describe "#update_vm_load_balancers" do
    it "decrements update_load_balancer and updates load balancers for all vms" do
      vms = Array.new(3) { Prog::Vm::Nexus.assemble("pub key", ps.project_id, name: "test-vm#{it}", private_subnet_id: ps.id).subject }
      vms.each { st.subject.add_vm(it) }
      nx.incr_update_load_balancer
      expect { nx.update_vm_load_balancers }.to hop("wait_update_vm_load_balancers")
      expect(st.subject.update_load_balancer_set?).to be false
      expect(st.children_dataset.where(prog: "Vnet::UpdateLoadBalancerNode", label: "update_load_balancer").count).to eq 3
    end
  end

  context "with vms and update_load_balancer children" do
    before do
      vms = Array.new(3) { Prog::Vm::Nexus.assemble("pub key", ps.project_id, name: "test-vm#{it}", private_subnet_id: ps.id).subject }
      vms.each { st.subject.add_vm(it) }
      expect { nx.update_vm_load_balancers }.to hop("wait_update_vm_load_balancers")
    end

    describe "#wait_update_vm_load_balancers" do
      it "naps for 1 second if not all children are done" do
        Strand.create(parent_id: st.id, prog: "UpdateLoadBalancerNode", label: "start", lease: Time.now + 10)
        expect { nx.wait_update_vm_load_balancers }.to nap(1)
      end

      it "hops to wait if all children are done" do
        st.children.map(&:destroy)
        expect { nx.wait_update_vm_load_balancers }.to hop("wait")
      end

      it "keeps update_load_balancer set if it is incremented while children are running" do
        nx.incr_update_load_balancer
        st.children.map(&:destroy)
        expect { nx.wait_update_vm_load_balancers }.to hop("wait")
        expect(st.subject.update_load_balancer_set?).to be true
      end
    end

    describe "#destroy" do
      it "adds destroy semaphore to all children and hops to wait_destroy children" do
        expect(nx).to receive(:decr_destroy)
        expect { nx.destroy }.to hop("wait_destroy_children")

        expect(Semaphore.where(name: "destroy").select_order_map(:strand_id)).to eq st.children.map(&:id).sort
      end
    end

    describe "#wait_destroy_children" do
      it "naps 5 if reap is not a success" do
        expect { nx.wait_destroy_children }.to nap(5)
      end

      it "creates LoadBalancerRemoveVm children and hops wait_all_vms_removed" do
        st.children_dataset.destroy
        expect { nx.wait_destroy_children }.to hop("wait_all_vms_removed")
        expect(Strand.where(prog: "Vnet::LoadBalancerRemoveVm", parent_id: nx.strand.id).count).to eq 3
      end
    end
  end

  describe "with a VM that can't get changes" do
    let(:hosts) {
      Array.new(2) { create_vm_host.tap { |vmh| Strand.create_with_id(vmh, prog: "Vm::HostNexus", label: "wait") } }
    }
    let(:vms) {
      hosts.map.with_index do |vmh, i|
        add_lb_vm(name: "vm#{i}", private_ipv4: "10.0.0.#{i + 1}/32", private_ipv6: "fd10:9b0b:6b4b:#{i + 1}::/64", public_ipv6: "2001:db8:#{i + 1}::/64").update(vm_host_id: vmh.id)
      end
    }
    let(:lb) { nx.load_balancer }

    def children(prog)
      st.children_dataset.where(prog:).all
    end

    def updated_vm_ids
      children("Vnet::UpdateLoadBalancerNode").map { it.stack[0]["subject_id"] }
    end

    def finish(children)
      children.each { it.update(exitval: "{}") }
    end

    def cert_child(vm, label)
      Strand.create(prog: "Vnet::CertServer", label:, stack: [{subject_id: lb.id, vm_id: vm.id}], parent_id: lb.id)
    end

    def start_update
      expect { nx.update_vm_load_balancers }.to hop("wait_update_vm_load_balancers")
    end

    def finish_update
      finish(children("Vnet::UpdateLoadBalancerNode"))
      expect { nx.wait_update_vm_load_balancers }.to hop("wait")
    end

    def lose_host
      hosts[1].strand.update(label: "unavailable")
    end

    def expect_missed_update
      # A new instance per run, as in production
      expect { described_class.new(st).wait }.to hop("rewrite_dns_records")
      expect { described_class.new(st).rewrite_dns_records }.to hop("wait")
      expect { described_class.new(st).wait }.to hop("update_vm_load_balancers")
      expect { described_class.new(st).update_vm_load_balancers }.to hop("wait_update_vm_load_balancers")
      expect(updated_vm_ids).to match_array(vms.map(&:id))
      finish_update
      expect(st.stack[0]).not_to have_key("missed_vm_ids")
      expect { described_class.new(st).wait }.to nap(86400)
    end

    before do
      lb.update(cert_enabled: false)
      vms
      lb.decr_rewrite_dns_records
    end

    it "updates all VMs at once if all hosts are up" do
      start_update
      expect(updated_vm_ids).to match_array(vms.map(&:id))
      expect { nx.wait_update_vm_load_balancers }.to nap(1)
      finish_update
      expect(st.stack[0]).not_to have_key("missed_vm_ids")
      expect { nx.wait }.to nap(86400)
    end

    VmHost::DOWN_STRAND_LABELS.each do |label|
      it "leaves out a VM whose host is in #{label}, and updates it when the host is back" do
        hosts[1].strand.update(label:)
        start_update
        expect(updated_vm_ids).to eq [vms[0].id]
        finish_update
        expect { nx.wait }.to nap(10)

        hosts[1].strand.update(label: "wait")
        expect_missed_update
      end
    end

    it "stays changeable while a host is down" do
      lose_host
      2.times do |i|
        lb.add_port(443 + i, 8443 + i)
        expect { described_class.new(st).wait }.to hop("update_vm_load_balancers")
        expect { described_class.new(st).update_vm_load_balancers }.to hop("wait_update_vm_load_balancers")
        finish_update
        expect { described_class.new(st).wait }.to hop("rewrite_dns_records")
        expect { described_class.new(st).rewrite_dns_records }.to hop("wait")
      end
    end

    it "keeps waiting for a VM if its host isn't known to be down" do
      start_update
      children("Vnet::UpdateLoadBalancerNode").each { it.update(try: 10) }
      expect { nx.wait_update_vm_load_balancers }.to nap(1)
      expect(Semaphore.where(name: "destroy")).to be_empty
      expect(st.stack[0]).not_to have_key("missed_vm_ids")
    end

    it "cancels a running update if the host turns out to be down, and updates the VM when the host is back" do
      start_update
      child = children("Vnet::UpdateLoadBalancerNode").find { it.stack[0]["subject_id"] == vms[1].id }
      lose_host
      2.times { expect { nx.wait_update_vm_load_balancers }.to nap(1) }
      expect(Semaphore.where(name: "destroy").select_map(:strand_id)).to eq [child.id]
      expect(child.reload.run).to be_a(Prog::Base::Exit)
      finish_update
      # The VM may have been detached
      expect { nx.wait }.to hop("rewrite_dns_records")
      nx = described_class.new(st)
      expect { nx.rewrite_dns_records }.to hop("wait")
      start_update
      finish_update
      nx.load_balancer.decr_update_load_balancer
      expect { described_class.new(st).wait }.to nap(10)

      hosts[1].strand.update(label: "wait")
      expect_missed_update
    end

    it "remembers all missed VMs if a second host is lost during an update" do
      lose_host
      start_update
      hosts[0].strand.update(label: "unavailable")
      expect { nx.wait_update_vm_load_balancers }.to nap(1)
      expect(st.stack[0]["missed_vm_ids"]).to match_array(vms.map(&:id))
    end

    it "forgets a missed VM that is no longer in the load balancer" do
      lose_host
      start_update
      finish_update
      lb.remove_vm(vms[1])
      expect { nx.wait }.to hop("rewrite_dns_records")
      nx = described_class.new(st)
      expect { nx.update_vm_load_balancers }.to hop("wait_update_vm_load_balancers")
      expect(st.stack[0]).not_to have_key("missed_vm_ids")
    end

    it "adds a VM without a host to DNS and updates it once it has one" do
      dns_zone
      vms[1].update(vm_host_id: nil, ephemeral_net6: nil)
      expect { nx.rewrite_dns_records }.to hop("wait")
      expect(DnsRecord.where(type: "AAAA").select_order_map(:data)).to eq ["2001:db8:1::2", "fd10:9b0b:6b4b:1::2"]

      # Its child only removes detached ports
      nx = described_class.new(st)
      expect { nx.update_vm_load_balancers }.to hop("wait_update_vm_load_balancers")
      child = children("Vnet::UpdateLoadBalancerNode").find { it.stack[0]["subject_id"] == vms[1].id }
      expect(child.run).to be_a(Prog::Base::Exit)
      finish_update
      expect { described_class.new(st).wait }.to nap(10)

      vms[1].update(vm_host_id: hosts[1].id, ephemeral_net6: "2001:db8:2::/64")
      expect_missed_update
      expect(DnsRecord.where(type: "AAAA", tombstoned: false).select_map(:data)).to include("2001:db8:2::2", "fd10:9b0b:6b4b:2::2")
    end

    it "doesn't wait for certificate changes of unreachable VMs, and leaves them to their children" do
      reachable = cert_child(vms[0], "setup_cert_server")
      unreachable = cert_child(vms[1], "setup_cert_server")
      ["wait_update_vm_load_balancers", "wait_cert_broadcast"].each do |label|
        lose_host
        expect { nx.public_send(label) }.to nap(1)

        finish([reachable])
        expect { nx.public_send(label) }.to hop("wait")
        expect(children("Vnet::CertServer").map(&:id)).to eq [unreachable.id]

        hosts[1].strand.update(label: "wait")
        expect { nx.public_send(label) }.to nap(1)
        reachable = cert_child(vms[0], "setup_cert_server")
      end
      expect(Semaphore.where(strand_id: unreachable.id)).to be_empty
    end

    context "with certificate children that run after the host is back" do
      # The certificate servers on the hosts, and whether they have a certificate
      let(:cert_servers) { {} }

      before do
        lb.certs.first.update(cert: "cert", csr_key: Clec::Cert.ec_key.to_der)
      end

      # Classes are frozen in frozen specs, so stub the instances instead
      def stub_cert_server_cmds(child)
        allow(child).to receive(:prog_run) do |&block|
          prog = child.load
          if (vm_host = prog.vm.vm_host)
            allow(vm_host.sshable).to receive(:_cmd) do |cmd, **|
              verb, name = cmd.split.last(2)
              case verb
              when "setup" then cert_servers[name] ||= false
              when "put-certificate" then cert_servers[name] = true
              when "stop_and_remove" then cert_servers.delete(name)
              end
            end
          end
          prog.run(&block)
        end
      end

      def run_cert_children(vm, labels = ["setup_cert_server", "remove_cert_server"])
        children("Vnet::CertServer")
          .select { it.exitval.nil? && it.stack[0]["vm_id"] == vm.id && labels.include?(it.label) }
          .sort_by { labels.index(it.label) }
          .each do |child|
            stub_cert_server_cmds(child)
            3.times { child.run unless child.exitval }
          end
      end

      it "gets back to wait if certificates were enabled and disabled during the outage" do
        lose_host
        lb.enable_cert_server
        run_cert_children(vms[0])
        expect(cert_servers).to eq(vms[0].inhost_name => true)
        lb.disable_cert_server
        lb.certs.each { it.update(cert: nil) }
        run_cert_children(vms[0])

        hosts[1].strand.update(label: "wait")
        run_cert_children(vms[1])
        expect(cert_servers).to be_empty
        expect { nx.wait_update_vm_load_balancers }.to hop("wait")
        expect(children("Vnet::CertServer")).to be_empty
      end

      it "never gives the certificate to a VM that was detached before it had a host" do
        vms[1].update(vm_host_id: nil)
        lb.enable_cert_server
        run_cert_children(vms[1])
        lb.detach_vm(vms[1])
        run_cert_children(vms[1], ["remove_cert_server"])
        start_update
        children("Vnet::UpdateLoadBalancerNode").find { it.stack[0]["subject_id"] == vms[1].id }.run
        expect(lb.load_balancer_vms_dataset.select_map(:vm_id)).to eq [vms[0].id]

        vms[1].update(vm_host_id: hosts[1].id)
        vms.each { run_cert_children(it) }
        expect(cert_servers).to eq(vms[0].inhost_name => true)
        finish_update
        expect(children("Vnet::CertServer")).to be_empty
      end

      [["setup_cert_server", "remove_cert_server"], ["remove_cert_server", "setup_cert_server"]].each do |labels|
        it "sets up the certificate server after disabling and enabling certificates, with #{labels[0]} first" do
          lb.enable_cert_server
          vms.each { run_cert_children(it) }
          lose_host
          lb.disable_cert_server
          lb.enable_cert_server

          hosts[1].strand.update(label: "wait")
          vms.each { run_cert_children(it, labels) }
          expect(cert_servers).to eq(vms.to_h { [it.inhost_name, true] })
          expect { nx.wait_update_vm_load_balancers }.to hop("wait")
        end
      end
    end

    it "still removes the VM on the lost host when the load balancer is deleted" do
      unreachable = cert_child(vms[1], "reshare_certificate")
      lose_host
      expect { nx.destroy }.to hop("wait_destroy_children")
      expect(unreachable.run).to be_a(Prog::Base::Exit)
      expect { nx.wait_destroy_children }.to hop("wait_all_vms_removed")
      expect(children("Vnet::LoadBalancerRemoveVm").map { it.stack[0]["subject_id"] }).to match_array(vms.map(&:id))
      expect { nx.wait_all_vms_removed }.to nap(5)
    end
  end

  describe "#wait_all_vms_removed" do
    it "naps 5 if reap is not a success" do
      Strand.create(parent_id: st.id, prog: "Vnet::LoadBalancerRemoveVm", label: "mark_vm_ports_as_evacuating", stack: [{}], lease: Time.now + 10)
      expect { nx.wait_all_vms_removed }.to nap(5)
    end

    it "exits and cleans up if reap is a success" do
      lb = nx.load_balancer
      expect { nx.wait_all_vms_removed }.to exit({"msg" => "load balancer deleted"})
        .and change { ps.strand.semaphores_dataset.where(name: "update_firewall_rules").count }.from(0).to(1)
      expect(lb).not_to exist
    end

    [1, 2].each do |version|
      it "deletes the public and private dns records with hostname_version=#{version}" do
        set_hostname_version(version)
        lb = nx.load_balancer
        names = [lb.hostname, lb.private_hostname].map { "#{it}." }
        names.each { dns_zone.insert_record(record_name: it, type: "A", ttl: 10, data: "10.0.0.5") }
        dns_zone.insert_record(record_name: "other.#{dns_zone.name}", type: "A", ttl: 10, data: "10.0.0.6")

        expect { nx.wait_all_vms_removed }.to exit({"msg" => "load balancer deleted"})
        expect(dns_zone.records_dataset.where(tombstoned: true).distinct.select_order_map(:name)).to eq(names.sort)
      end
    end

    it "leaves no live dns record of the old or new names of a renamed load balancer" do
      live_names = lambda do
        dns_zone.purge_obsolete_records
        names = dns_zone.records_dataset.where(tombstoned: false).distinct.select_order_map(:name)
        dns_zone.records_dataset.update(created_at: Sequel[:created_at] - Sequel.cast("1 minute", :interval))
        names
      end
      other = "other.#{dns_zone.name}."
      dns_zone.insert_record(record_name: other, type: "A", ttl: 10, data: "10.0.0.6")
      lb = nx.load_balancer
      lb.update(cert_enabled: false)
      add_lb_vm(stack: "ipv4", name: "vm", private_ipv4: "10.0.0.5/32", private_ipv6: "fd10:9b0b:6b4b:8fb2::/64", public_ipv4: "203.0.113.1/32")
      suffixes = ["#{lb.ubid}.lb2.ubicloud.com.", "#{lb.ubid}.private.lb2.ubicloud.com."]

      expect { nx.rewrite_dns_records }.to hop("wait")
      expect(live_names.call).to contain_exactly(other, *suffixes.map { "test-lb.#{it}" })

      lb.update(name: "new-lb")
      expect { nx.rewrite_dns_records }.to hop("wait")
      expect(live_names.call).to contain_exactly(other, *["test-lb", "new-lb"].product(suffixes).map { it.join(".") })

      expect { nx.wait_all_vms_removed }.to exit({"msg" => "load balancer deleted"})
      expect(live_names.call).to eq([other])
    end

    it "deletes only the public dns record if a custom hostname is used" do
      dns_zone.insert_record(record_name: "other.#{dns_zone.name}", type: "A", ttl: 10, data: "10.0.0.6")
      custom_zone = DnsZone.create(project_id: ps.project_id, name: "k8s.ubicloud.com")
      lb = described_class.assemble(ps.id, name: "custom-lb", src_port: 80, dst_port: 8080,
        custom_hostname_prefix: "apiserver", custom_hostname_dns_zone_id: custom_zone.id).subject
      custom_zone.insert_record(record_name: lb.hostname, type: "A", ttl: 10, data: "203.0.113.5")

      expect { described_class.new(lb.strand).wait_all_vms_removed }.to exit({"msg" => "load balancer deleted"})
      expect(custom_zone.records_dataset.where(tombstoned: true).select_map(:name)).to eq(["apiserver.k8s.ubicloud.com."])
      expect(dns_zone.records_dataset.where(tombstoned: true)).to be_empty
    end

    it "exits without deleting dns record if no dns zone" do
      expect(Config).to receive(:load_balancer_service_project_id).and_return("00000000-0000-0000-0000-000000000000")
      lb_id = nx.load_balancer.id
      expect { nx.wait_all_vms_removed }.to exit({"msg" => "load balancer deleted"})
      expect(LoadBalancer[lb_id]).to be_nil
    end
  end

  describe "#rewrite_dns_records" do
    def dns_records_for(hostname)
      DnsRecord.where(dns_zone_id: dns_zone.id, tombstoned: false)
        .where(Sequel.like(:name, "%#{DB.dataset.escape_like(hostname)}.%")).all
    end

    ipv4_on = {"ipv4" => true, "ipv6" => false, "dual" => true}
    ipv6_on = {"ipv4" => false, "ipv6" => true, "dual" => true}
    bools = [true, false].freeze

    # With the current production code, rewrite_dns_records naps 5 when a
    # VM's public IP is expected but not yet assigned:
    # - ipv6_enabled && !ip6_string => nap 5
    # - ipv4_enabled && !ip4_string && ip4_enabled (on VM) => nap 5
    # Test VMs default to ip4_enabled=false, so only the ipv6 case triggers.
    ["ipv4", "ipv6", "dual"].each do |stack|
      bools.each do |has_pub4|
        bools.each do |has_pub6|
          bools.each do |has_private|
            [1, 2].freeze.each do |hostname_version|
              # If ipv6 is enabled for this stack but no public ipv6 assigned, code naps
              expects_nap = ipv6_on[stack] && !has_pub6

              it "#{stack} stack, pub4=#{has_pub4}, pub6=#{has_pub6}, private=#{has_private}, hostname_version=#{hostname_version}" do
                set_hostname_version(hostname_version)

                vm_args = {name: "vm", private_ipv4: "10.0.0.1/32", private_ipv6: "fd10:9b0b:6b4b:8fb2::/64"}
                vm_args[:public_ipv4] = "203.0.113.1/32" if has_pub4
                vm_args[:public_ipv6] = "2001:db8:1::/64" if has_pub6
                add_lb_vm(stack:, **vm_args)
                hostname = nx.load_balancer.hostname
                nx.load_balancer.custom_hostname = hostname unless has_private

                if expects_nap
                  expect { nx.rewrite_dns_records }.to nap(5)
                  expect(DnsRecord.where(dns_zone_id: dns_zone.id, tombstoned: false).all).to be_empty
                else
                  expect { nx.rewrite_dns_records }.to hop("wait")

                  expected = []
                  if ipv4_on[stack]
                    expected << [:pub, "A", "203.0.113.1"] if has_pub4
                    expected << [:priv, "A", "10.0.0.1"] if has_private
                  end
                  if ipv6_on[stack]
                    expected << [:pub, "AAAA", "2001:db8:1::2"] if has_pub6
                    expected << [:priv, "AAAA", "fd10:9b0b:6b4b:8fb2::2"] if has_private
                  end

                  expected_records = expected.map { |prefix, type, data|
                    name = (prefix == :pub) ? hostname : nx.load_balancer.private_hostname
                    [name, type, data]
                  }
                  domain = Config.send((hostname_version == 1) ? :load_balancer_service_hostname : :load_balancer_service_hostname_v2)
                  records = dns_records_for(domain).map { [it.name.chomp("."), it.type, it.data] }.uniq
                  expect(records).to match_array(expected_records)
                end
              end
            end
          end
        end
      end
    end

    it "does not rewrite dns records if no vms" do
      expect { nx.rewrite_dns_records }.to hop("wait")
      expect(DnsRecord.all).to be_empty
    end

    it "does not check vms to dns if no dns zone" do
      nx
      expect(Config).to receive(:load_balancer_service_project_id).and_return("00000000-0000-0000-0000-000000000000")
      expect { nx.rewrite_dns_records }.to hop("wait")
      expect(DnsRecord.all).to be_empty
    end

    it "naps 5 if VM public IPv4 address is not yet assigned but ip4_enabled" do
      vm = add_lb_vm(
        stack: "dual",
        name: "ipv4-pending-vm",
        private_ipv4: "10.0.0.7/32",
        private_ipv6: "fd10:9b0b:6b4b:8fb2::/64",
        public_ipv6: "2001:db8:2::/64",
      )
      vm.update(ip4_enabled: true)
      expect { nx.rewrite_dns_records }.to nap(5)
      expect(DnsRecord.where(dns_zone_id: dns_zone.id, tombstoned: false).all).to be_empty
    end

    it "rewriting repeatedly is relatively safe" do
      add_lb_vm(
        stack: "dual",
        name: "ipv4-pending-vm",
        private_ipv4: "10.0.0.7/32",
        private_ipv6: "fd10:9b0b:6b4b:8fb2::/64",
        public_ipv6: "2001:db8:2::/64",
        public_ipv4: "203.0.113.1/32",
      )

      expect { nx.rewrite_dns_records }.to hop("wait")
      expect(dns_zone.reload.records.count).to eq(4) # Private IPv4, Private IPv6, Public IPv4, Public IPv6

      100.times { expect { nx.rewrite_dns_records }.to hop("wait") }

      expect(dns_zone.reload.records.count).to eq(804) # 4 records to tombstone the previous ones and 4 records to add
    end

    describe "with a lost VM" do
      let(:vms) {
        Array.new(2) { |i| add_lb_vm(stack: "ipv6", name: "vm#{i}", private_ipv4: "10.0.0.#{i + 1}/32", private_ipv6: "fd10:9b0b:6b4b:#{i + 1}::/64", public_ipv6: "2001:db8:#{i + 1}::/64") }
      }

      def public_addresses
        DnsRecord.dataset.destroy
        expect { nx.rewrite_dns_records }.to hop("wait")
        dns_records_for(nx.load_balancer.hostname).map(&:data).uniq.sort
      end

      def set_state(vm, state)
        nx.load_balancer.vm_ports_by_vm(vm).update(state:)
        nx.load_balancer.reload
      end

      def use_for_kubernetes_api
        allow(Config).to receive(:kubernetes_service_project_id).and_return(ps.project_id)
        Prog::Kubernetes::KubernetesClusterNexus.assemble(name: "kc", project_id: ps.project_id, location_id: Location::HETZNER_FSN1_ID).subject.update(api_server_lb_id: st.id)
      end

      it "leaves it out of the name of a Kubernetes API server, but never all VMs" do
        use_for_kubernetes_api
        vms.each { set_state(it, "up") }
        expect(public_addresses).to eq ["2001:db8:1::2", "2001:db8:2::2"]

        set_state(vms[0], "down")
        expect(public_addresses).to eq ["2001:db8:2::2"]

        set_state(vms[1], "down")
        expect(public_addresses).to eq ["2001:db8:1::2", "2001:db8:2::2"]
      end

      it "keeps it in the name of other load balancers" do
        set_state(vms[0], "up")
        expect(public_addresses).to eq ["2001:db8:1::2", "2001:db8:2::2"]
      end
    end

    it "writes public records to the custom zone and does not write private records when a custom hostname is used" do
      dns_zone
      custom_zone = DnsZone.create(project_id: ps.project_id, name: "k8s.ubicloud.com")
      lb = described_class.assemble(ps.id, name: "custom-lb", src_port: 80, dst_port: 8080,
        custom_hostname_prefix: "apiserver", custom_hostname_dns_zone_id: custom_zone.id).subject
      custom_nx = described_class.new(lb.strand)
      vm = create_vm_with_ips(name: "cvm", private_ipv4: "10.0.0.5/32", private_ipv6: "fd10:9b0b:6b4b:8fb2::/64", public_ipv4: "203.0.113.5/32", public_ipv6: "2001:db8:9::/64")
      lb.add_vm(vm)

      expect { custom_nx.rewrite_dns_records }.to hop("wait")

      expect(custom_zone.reload.records.map(&:name).uniq).to eq(["apiserver.k8s.ubicloud.com."])
      expect(dns_zone.reload.records.map(&:name).uniq).to eq([])
    end
  end
end
