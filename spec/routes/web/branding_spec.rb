# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Clover, "branding" do
  let(:user) { create_account }
  let(:project) { user.create_project_with_default_policy("project-1") }

  def last_mail_html
    Mail::TestMailer.deliveries.last.html_part.body.decoded
  end

  describe "product name" do
    before do
      allow(Config).to receive(:product_name).and_return("Example Cloud")
    end

    it "is used in page titles, logo alternative text and the footer" do
      allow(Config).to receive(:managed_service).and_return(true)
      visit "/login"
      expect(page.title).to eq("Example Cloud - Login")
      expect(page).to have_css("img[alt='Example Cloud']")
      expect(page).to have_content("By using Example Cloud console")

      login(user.email)
      visit "#{project.path}/dashboard"
      expect(page.title).to eq("Example Cloud - project-1 Dashboard")
      expect(page).to have_css("img[alt='Example Cloud']")
      expect(page.html).not_to include("Ubicloud")
    end

    it "is used in email subjects, sign-off and copyright" do
      visit "/reset-password-request"
      fill_in "Email Address", with: user.email
      click_button "Request Password Reset"

      mail = Mail::TestMailer.deliveries.last
      expect(mail.subject).to eq("Reset Example Cloud Account Password")
      expect(last_mail_html).to include("Example Cloud. All rights reserved.")
      expect(last_mail_html).to include("alt=\"Example Cloud\"")
      expect(last_mail_html).not_to include("Ubicloud")
    end
  end

  describe "support email" do
    before do
      allow(Config).to receive(:support_email).and_return("help@example.com")
    end

    it "is used in the footer, flash messages and emails" do
      visit "/login"
      expect(page).to have_link(href: "mailto:help@example.com")

      user.suspend
      fill_in "Email Address", with: user.email
      click_button "Sign in"
      fill_in "Password", with: TEST_USER_PASSWORD
      click_button "Sign in"
      expect(page).to have_flash_error(/reach out to our support team at help@example\.com\.\z/)
      expect(Mail::TestMailer.deliveries.last.body.encoded).to include("help@example.com")
    end
  end

  describe "logos and favicon" do
    before do
      allow(Config).to receive_messages(
        logo_path: "/brand/logo.png",
        logo_white_path: "/brand/logo-white.png",
        favicon_path: "/brand/favicon.svg",
      )
    end

    it "use the configured paths in the console and emails" do
      visit "/login"
      expect(page).to have_css("img[src='/brand/logo.png']")
      expect(page).to have_css("link[rel=icon][href='/brand/favicon.svg'][type='image/svg+xml']", visible: :all)

      login(user.email)
      visit "#{project.path}/dashboard"
      expect(page).to have_css("img[src='/brand/logo-white.png']")
      expect(page).to have_css("img[src='/brand/logo.png']")
      expect(page.html).not_to include("logo-primary.png")

      Util.send_email(user.email, "Subject", body: ["Body"])
      expect(last_mail_html).to include("src=\"#{Config.base_url}/brand/logo.png\"")
    end
  end

  describe "primary colour" do
    it "keeps the default colours when PRIMARY_COLOR is not set" do
      visit "/login"
      expect(page.html).not_to include("<style>")

      Util.send_email(user.email, "Subject", body: ["Body"], button_title: "Button", button_link: "https://example.com")
      expect(last_mail_html).to include("background-color: #ea580c;")
    end

    it "replaces the console and email colours when PRIMARY_COLOR is set" do
      allow(Config).to receive(:primary_color).and_return("#2563eb")
      visit "/login"
      expect(page.find("head style", visible: :all).native.text).to eq(Branding.console_style)

      Util.send_email(user.email, "Subject", body: ["Body"], button_title: "Button", button_link: "https://example.com")
      expect(last_mail_html).to include("background-color: #2563eb;")
      expect(last_mail_html).not_to include("#ea580c")
    end
  end

  describe "source code link" do
    before do
      allow(Config).to receive_messages(source_code_url: "https://git.example.com/cloud", git_commit_hash: "abc12345")
    end

    it "is not shown by default" do
      visit "/login"
      expect(page).to have_link(href: "https://git.example.com/cloud")
      expect(page).to have_no_link("Source code (abc12345)")
      expect(page).to have_no_link(href: "https://git.example.com/cloud/tree/abc12345")

      login(user.email)
      visit "#{project.path}/dashboard"
      expect(page).to have_no_link(href: "https://git.example.com/cloud/tree/abc12345")
    end

    it "is the repository link in the email footer" do
      Util.send_email(user.email, "Subject", body: ["Body"])
      expect(last_mail_html).to include("href=\"https://git.example.com/cloud\"")
      expect(last_mail_html).not_to include("github.com/ubicloud/ubicloud")
    end

    it "is shown in the footer and the top bar when SHOW_SOURCE_CODE_LINK is set" do
      allow(Config).to receive(:show_source_code_link).and_return(true)
      visit "/login"
      expect(page).to have_link("Source code (abc12345)", href: "https://git.example.com/cloud/tree/abc12345")
      expect(page).to have_link(href: "https://git.example.com/cloud")

      login(user.email)
      visit "#{project.path}/dashboard"
      expect(page).to have_css("a[title='Source code (abc12345)'][href='https://git.example.com/cloud/tree/abc12345']")
    end
  end

  describe "file names" do
    before do
      allow(Config).to receive(:product_name).and_return("Example Cloud")
    end

    it "name the recovery codes download after the product" do
      login(user.email)
      visit "/account/multifactor-manage"
      click_link "Enable"
      totp = ROTP::TOTP.new(find_by_id("otp-secret").text)
      fill_in "Authentication Code", with: totp.now
      click_button "Enable One-Time Password Authentication"
      expect(page).to have_css("a[download='example-cloud-recovery-codes.txt']")
    end
  end

  describe "PostgreSQL on AWS page" do
    it "is linked from the PostgreSQL create page with the default website" do
      location = create_private_location(project:)
      Location.where(id: location.id).update(project_id: nil, visible: true)
      login(user.email)

      visit "#{project.path}/postgres/create"
      expect(page).to have_link("BYOC (AWS)", href: "https://www.ubicloud.com/postgresql-on-aws-high-iops")

      project.set_ff_private_locations(true)
      visit "#{project.path}/postgres/create"
      expect(page).to have_link("Learn more", href: "https://www.ubicloud.com/postgresql-on-aws-high-iops")
    end
  end

  describe "website and documentation links" do
    before do
      allow(Config).to receive_messages(
        website_url: "https://www.example.com",
        docs_url: "https://docs.example.com",
        changelog_url: "https://www.example.com/changelog",
        support_url: "https://www.example.com/support",
        terms_of_service_url: "https://www.example.com/terms",
        privacy_policy_url: "https://www.example.com/privacy",
        managed_service: true,
      )
    end

    it "use the configured URLs" do
      visit "/login"
      expect(page).to have_link("terms of service", href: "https://www.example.com/terms")
      expect(page).to have_link("privacy policy", href: "https://www.example.com/privacy")

      login(user.email)
      visit "#{project.path}/dashboard"
      expect(page).to have_link(href: "https://docs.example.com/overview?ref=console")
      expect(page).to have_link(href: "https://www.example.com/changelog")
      expect(page).to have_link(href: "https://docs.example.com")
      expect(page).to have_link(href: "https://www.example.com/support")
      expect(page.html).not_to include("www.ubicloud.com")
    end

    it "leave out the terms of service when they have no page" do
      allow(Config).to receive(:terms_of_service_url).and_return("")
      visit "/login"
      expect(page).to have_content("By using Ubicloud console you agree to our privacy policy")
      expect(page).to have_no_link("terms of service")
    end

    it "leave out the notice when neither the terms of service nor the privacy policy has a page" do
      allow(Config).to receive_messages(terms_of_service_url: "", privacy_policy_url: "")
      visit "/login"
      expect(page).to have_no_content("you agree to our")
    end
  end
end
