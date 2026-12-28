# frozen_string_literal: true

class Prog::Vnet::CertServer < Prog::Base
  subject_is :load_balancer
  frame_reader :vm_id

  def vm
    @vm ||= Vm[vm_id]
  end

  def before_run
    super
    pop "vm is destroyed" unless vm
  end

  label def reshare_certificate
    pop_unless_needed
    nap 5 unless vm.vm_host
    put_cert_to_vm

    pop "certificate is reshared"
  end

  label def setup_cert_server
    pop_unless_needed
    nap 5 unless vm.vm_host
    vm.vm_host.sshable.cmd("sudo host/bin/setup-cert-server setup :inhost_name", inhost_name:)
    hop_put_certificate
  end

  label def put_certificate
    pop_unless_needed
    nap 5 unless load_balancer.active_cert&.cert
    put_cert_to_vm
    pop "certificate server is setup"
  end

  label def remove_cert_server
    pop "certificate server is needed again" if strand.parent_id == subject_id && cert_server_needed?
    pop "vm has no host" unless vm.vm_host
    vm.vm_host.sshable.cmd("sudo host/bin/setup-cert-server stop_and_remove :inhost_name", inhost_name:)
    pop "certificate resources and server are removed"
  end

  def cert_server_needed?
    return false unless vm.load_balancer&.cert_enabled

    vm.load_balancer_vm_ports_dataset.where(state: ["evacuating", "detaching"]).empty?
  end

  def pop_unless_needed
    pop "certificate server is not needed" unless vm.load_balancer&.id == subject_id && cert_server_needed?
  end

  def put_cert_to_vm
    cert = load_balancer.active_cert
    fail "BUG: certificate is nil" unless cert&.cert

    cert_payload = cert.cert
    cert_key_payload = OpenSSL::PKey::EC.new(cert.csr_key).to_pem

    vm.vm_host.sshable.cmd("sudo host/bin/setup-cert-server put-certificate :inhost_name", inhost_name:, stdin: JSON.generate({cert_payload: cert_payload.to_s, cert_key_payload: cert_key_payload.to_s}))
  end

  def inhost_name
    vm.inhost_name
  end
end
