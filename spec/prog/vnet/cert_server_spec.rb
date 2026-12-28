# frozen_string_literal: true

RSpec.describe Prog::Vnet::CertServer do
  subject(:nx) {
    described_class.new(st)
  }

  let(:st) {
    Strand.create(prog: "Vnet::CertServer", stack: [{"subject_id" => lb.id, "vm_id" => vm.id}], label: "update_load_balancer")
  }

  let(:cert) {
    lb.certs.first
  }

  let(:lb) {
    prj = Project.create(name: "test-prj")
    ps = Prog::Vnet::SubnetNexus.assemble(prj.id, name: "test-ps").subject
    lb = Prog::Vnet::LoadBalancerNexus.assemble(ps.id, name: "test-lb", src_port: 80, dst_port: 8080, cert_enabled: true).subject
    dz = DnsZone.create(name: "test-dns-zone", project_id: prj.id)
    cert = Prog::Vnet::CertNexus.assemble("test-host-name", dz.id).subject
    cert.update(cert: "cert", csr_key: Clec::Cert.ec_key.to_der)
    lb.add_cert(cert)
    lb
  }

  let(:vmh) { create_vm_host }
  let(:vm) { create_vm(vm_host_id: vmh.id) }

  before { lb.add_vm(vm) }

  def sshable
    @sshable ||= nx.vm.vm_host.sshable
  end

  describe ".before_run" do
    it "pops if vm is nil" do
      refresh_frame(nx, new_frame: {"subject_id" => lb.id, "vm_id" => SecureRandom.uuid})
      expect { nx.before_run }.to exit({"msg" => "vm is destroyed"})
    end

    it "pops if destroy semaphore is set" do
      nx.incr_destroy
      expect { nx.before_run }.to exit({"msg" => "exiting early due to destroy semaphore"})
    end

    it "if vm exists, does nothing" do
      expect { nx.before_run }.not_to exit
    end
  end

  ["reshare_certificate", "setup_cert_server", "put_certificate"].each do |label|
    describe "##{label} that is no longer needed" do
      def expect_nothing_done(label)
        expect(sshable).not_to receive(:_cmd)
        expect { nx.public_send(label) }.to exit({"msg" => "certificate server is not needed"})
      end

      it "does nothing if certificates are disabled" do
        lb.update(cert_enabled: false)
        expect_nothing_done(label)
      end

      it "does nothing if the vm is no longer in the load balancer" do
        lb.remove_vm(vm)
        expect_nothing_done(label)
      end

      it "does nothing if the vm is in another load balancer" do
        lb.remove_vm(vm)
        Prog::Vnet::LoadBalancerNexus.assemble(lb.private_subnet_id, name: "other-lb", src_port: 80, dst_port: 8080, cert_enabled: true).subject.add_vm(vm)
        expect_nothing_done(label)
      end

      it "does nothing if the vm is being detached" do
        lb.detach_vm(vm)
        expect_nothing_done(label)
      end

      it "does nothing if the vm is being evacuated" do
        lb.evacuate_vm(vm)
        expect_nothing_done(label)
      end
    end
  end

  describe "#reshare_certificate" do
    it "waits if the vm has no host yet" do
      vm.update(vm_host_id: nil)
      expect { nx.reshare_certificate }.to nap(5)
    end

    it "puts the certificate and pops" do
      expect(sshable).to receive(:_cmd).with("sudo host/bin/setup-cert-server put-certificate #{vm.inhost_name}", stdin: JSON.generate({cert_payload: "cert", cert_key_payload: OpenSSL::PKey::EC.new(cert.csr_key).to_pem}))
      expect { nx.reshare_certificate }.to exit({"msg" => "certificate is reshared"})
    end
  end

  describe "#put_certificate" do
    it "puts the certificate to vm and hops to start_certificate_server" do
      expect(sshable).to receive(:_cmd).with("sudo host/bin/setup-cert-server put-certificate #{vm.inhost_name}", stdin: JSON.generate({cert_payload: "cert", cert_key_payload: OpenSSL::PKey::EC.new(cert.csr_key).to_pem}))
      expect { nx.put_certificate }.to exit({"msg" => "certificate server is setup"})
    end

    it "naps if load_balancer.active_cert is nil" do
      lb.certs.each(&:destroy)
      expect { nx.put_certificate }.to nap(5)
    end
  end

  describe "#setup_cert_server" do
    it "waits if the vm has no host yet" do
      vm.update(vm_host_id: nil)
      expect { nx.setup_cert_server }.to nap(5)
    end

    it "starts the certificate server if the load balancer has no ports" do
      lb.ports.each { lb.remove_port(it) }
      expect(sshable).to receive(:_cmd).with("sudo host/bin/setup-cert-server setup #{vm.inhost_name}")
      expect { nx.setup_cert_server }.to hop("put_certificate")
    end

    it "starts the certificate server and pops" do
      expect(sshable).to receive(:_cmd).with("sudo host/bin/setup-cert-server setup #{vm.inhost_name}")
      expect { nx.setup_cert_server }.to hop("put_certificate")
    end
  end

  describe "#remove_cert_server" do
    it "has nothing to remove if the vm has no host yet" do
      vm.update(vm_host_id: nil)
      expect { nx.remove_cert_server }.to exit({"msg" => "vm has no host"})
    end

    def expect_removal
      expect(sshable).to receive(:_cmd).with("sudo host/bin/setup-cert-server stop_and_remove #{vm.inhost_name}")
      expect { nx.remove_cert_server }.to exit({"msg" => "certificate resources and server are removed"})
    end

    it "removes the certificate files and server for LoadBalancerRemoveVm, even if certificates are enabled" do
      parent = Strand.create(prog: "Vnet::LoadBalancerRemoveVm", label: "wait_for_cert_server_removal", parent_id: lb.id, stack: [{"subject_id" => vm.id}])
      st.update(parent_id: parent.id)
      expect_removal
    end

    context "when started by the load balancer" do
      before { st.update(parent_id: lb.id) }

      it "does nothing if certificates were enabled again" do
        lb.disable_cert_server
        lb.enable_cert_server
        expect(sshable).not_to receive(:_cmd)
        expect { nx.remove_cert_server }.to exit({"msg" => "certificate server is needed again"})
      end

      it "removes the certificate server if certificates are disabled" do
        lb.disable_cert_server
        expect_removal
      end

      it "removes the certificate server of a vm that is being detached" do
        lb.detach_vm(vm)
        expect_removal
      end

      it "removes the certificate server of a vm that is being evacuated" do
        lb.evacuate_vm(vm)
        expect_removal
      end

      it "removes the certificate server of a vm that is no longer in the load balancer" do
        lb.remove_vm(vm)
        expect_removal
      end
    end
  end

  describe ".put_cert_to_vm" do
    it "fails if certificate is nil" do
      lb.certs.each(&:destroy)
      expect { nx.put_cert_to_vm }.to raise_error(RuntimeError, "BUG: certificate is nil")
    end

    it "fails if certificate payload is nil" do
      cert.update(cert: nil)
      expect { nx.put_cert_to_vm }.to raise_error(RuntimeError, "BUG: certificate is nil")
    end
  end
end
