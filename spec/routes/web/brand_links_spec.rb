# frozen_string_literal: true

require_relative "spec_helper"

# Renders the console with the settings of a brand that has a website, terms, a
# privacy policy and a support address, but no documentation or changelog of its
# own, and checks that nothing leads to Ubicloud's website.
RSpec.describe Clover, "brand links" do
  let(:user) { create_account }
  let(:project) { user.create_project_with_default_policy("project-1") }
  let(:service_project) { Project.create(name: "service") }

  let(:terms_url) { "https://www.cuemby.com/en-us/terms-of-service" }
  let(:privacy_url) { "https://www.cuemby.com/en-us/privacy-policy" }
  let(:source_url) { "https://github.com/cuemby/ubicloud" }
  let(:support_mail) { "mailto:support@cuemby.com" }

  # Identifiers inside customers' clusters, which are not links.
  let(:identifiers) { %r{csi\.ubicloud\.com|ubicloud\.com/nodepool} }
  let(:url_attributes) { %w[href action src] }
  let(:ubicloud_site) { %r{ubicloud\.(com|app)\b|github\.com/ubicloud\b}i }

  before do
    allow(Config).to receive_messages(
      product_name: "Cuemby Cloud",
      support_email: "support@cuemby.com",
      website_url: "https://www.cuemby.com",
      docs_url: "",
      changelog_url: "",
      support_url: "",
      terms_of_service_url: terms_url,
      privacy_policy_url: privacy_url,
      source_code_url: source_url,
      show_source_code_link: true,
      managed_service: true,
      github_app_name: "runner-app",
      stripe_secret_key: "secret_key",
      postgres_service_hostname: "postgres.example.com",
      postgres_service_hostname_v3: "pg.example.com",
      minio_host_name: "minio.example.com",
      victoria_metrics_host_name: "metrics.example.com",
      parseable_host_name: "logs.example.com",
      inference_dns_zone: "ai.example.com",
      load_balancer_service_hostname: "lb.example.com",
      load_balancer_service_hostname_v2: "lb.example.com",
      kubernetes_service_project_id: service_project.id,
      postgres_service_project_id: service_project.id,
    )
  end

  def expect_no_ubicloud_links(html, where)
    doc = Nokogiri::HTML(html)
    urls = doc.css("[href], [action], [src]").flat_map { |node| url_attributes.filter_map { node[it] } }
    text = doc.css("body").text.gsub(identifiers, "")
    expect(urls.grep(ubicloud_site)).to eq([]), "#{where} links to #{urls.grep(ubicloud_site).uniq}"
    expect(text).not_to match(ubicloud_site), "#{where} mentions #{text[ubicloud_site]}"
    expect(doc.css("a[href='']").map(&:text)).to eq([]), "#{where} has a link without an address"
  end

  # Opens the pages and every page of the console they lead to, once per kind
  # of page, and returns the paths.
  def crawl(*queue)
    seen = {}
    until queue.empty?
      path = queue.shift
      next if seen[path]

      seen[path] = true
      visit path
      expect(page.status_code).to eq(200), "#{path} returned #{page.status_code}"
      next unless page.response_headers["content-type"].start_with?("text/html")

      expect_no_ubicloud_links(page.html, path)
      page.all("a[href^='/']", visible: :all).each do
        # /github/create leads to GitHub
        queue << it[:href].sub(/#.*/, "") unless it[:href].end_with?("/github/create")
      end
    end
    seen.keys
  end

  it "are absent from the signed-out pages" do
    %w[/login /create-account /reset-password-request /verify-account-resend].each do |path|
      visit path
      expect(page.status_code).to eq(200)
      expect_no_ubicloud_links(page.html, path)
      expect(page).to have_link("terms of service", href: terms_url)
      expect(page).to have_link("privacy policy", href: privacy_url)
      expect(page).to have_link("Support", href: support_mail)
      expect(page).to have_link("GitHub", href: source_url)
    end
  end

  it "are absent from the signed-in pages" do
    vm_host = create_vm_host
    project.set_ff_private_locations(true)
    subnet = Prog::Vnet::SubnetNexus.assemble(project.id, name: "subnet-1", location_id: Location::HETZNER_FSN1_ID).subject
    Prog::Vm::Nexus.assemble("ssh-ed25519 key", project.id, name: "vm-1", private_subnet_id: subnet.id).subject
      .update(vm_host_id: vm_host.id)
    lb = Prog::Vnet::LoadBalancerNexus.assemble(subnet.id, name: "lb-1", src_port: 80, dst_port: 80, cert_enabled: true).subject
    pg = Prog::Postgres::PostgresResourceNexus.assemble(project_id: project.id, location_id: Location::HETZNER_FSN1_ID, name: "pg-1", target_vm_size: "standard-2", target_storage_size_gib: 128).subject
    kc = Prog::Kubernetes::KubernetesClusterNexus.assemble(name: "k8s-1", version: Option.selectable_kubernetes_versions.first, project_id: project.id, location_id: Location::HETZNER_FSN1_ID).subject
    installation = GithubInstallation.create(installation_id: 123, name: "test-user", type: "User", project_id: project.id, created_at: Time.now - 10 * 24 * 60 * 60)

    login(user.email)
    github = "#{project.path}/github/#{installation.ubid}"
    paths = crawl("/project", "#{project.path}/dashboard", "#{project.path}/cli?multi=t", "#{github}/runner")

    expect(paths).to include(
      "/account",
      "#{project.path}/cli",
      "#{project.path}/user",
      "#{project.path}/token",
      "#{project.path}/vm/create",
      "#{project.path}/postgres/create",
      "#{project.path}#{lb.path}/settings",
      "#{project.path}#{pg.path}/networking",
      "#{project.path}#{kc.path}/networking",
      "#{github}/cache",
      "#{github}/setting",
    )
  end

  it "leave sentences that read well without them" do
    location = create_private_location(project:)
    Location.where(id: location.id).update(project_id: nil, visible: true)
    subnet = Prog::Vnet::SubnetNexus.assemble(project.id, name: "subnet-1", location_id: Location::HETZNER_FSN1_ID).subject
    lb = Prog::Vnet::LoadBalancerNexus.assemble(subnet.id, name: "lb-1", src_port: 80, dst_port: 80, cert_enabled: true).subject
    installation = GithubInstallation.create(installation_id: 123, name: "test-user", type: "User", project_id: project.id, created_at: Time.now - 10 * 24 * 60 * 60)
    login(user.email)

    {
      "/dashboard" => "reach out to our support team for help at support@cuemby.com.",
      "/cli" => "a web version of Cuemby Cloud's CLI. You can use it without installing the CLI.",
      "/vm/create" => "We recommend using the default subnet for most use-cases.",
      "/postgres/create" => "To run Cuemby Cloud Postgres in your own AWS account using BYOC (AWS), email us at support@cuemby.com",
      "/github/#{installation.ubid}/runner" => "More options",
      "/github/#{installation.ubid}/cache" => "Entries appear here once your workflows use Cuemby Cloud Cache.",
      "/github/#{installation.ubid}/setting" => "cache service without modifying your workflow files.",
    }.each do |path, text|
      visit "#{project.path}#{path}"
      expect(page).to have_content(text)
      expect(page).to have_no_content(/documentation|learn more/i)
      expect(page).to have_no_link(href: /postgresql-on-aws-high-iops/)
      expect_no_ubicloud_links(page.html, path)
    end

    visit "#{project.path}/dashboard"
    expect(page).to have_link("Get Support", href: support_mail)
    expect(page).to have_no_css("a[title=Changelog]")

    project.set_ff_private_locations(true)
    visit "#{project.path}/postgres/create"
    expect(page).to have_content("You can also run Cuemby Cloud Postgres in your own AWS account with Bring-Your-Own-Cloud.")
    expect(page).to have_no_link(href: /postgresql-on-aws-high-iops/)

    %w[overview settings].each do |tab|
      visit "#{project.path}#{lb.path}/#{tab}"
      expect(page).to have_no_content("Learn more")
    end
  end

  it "are absent from the last step of the GitHub setup and from emails" do
    GithubInstallation.create(installation_id: 123, name: "test-user", type: "User", project_id: project.id, created_at: Time.now - 10 * 24 * 60 * 60)
    project.update(billing_info_id: BillingInfo.create(stripe_id: "cus_1").id)
    PaymentMethod.create(billing_info_id: project.billing_info_id, stripe_id: "pm_1")
    login(user.email)
    visit "#{project.path}/github/setup"
    expect(page).to have_content("Point your workflows at Cuemby Cloud")
    expect(page).to have_no_content("Browse all runner types")
    expect_no_ubicloud_links(page.html, "the GitHub setup")

    Util.send_email(user.email, "Subject", greeting: "Hello,", body: ["Body"], button_title: "Button", button_link: "https://example.com")
    expect_no_ubicloud_links(Mail::TestMailer.deliveries.last.html_part.body.decoded, "email")
  end
end
