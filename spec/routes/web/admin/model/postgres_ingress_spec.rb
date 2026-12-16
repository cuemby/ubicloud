# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe CloverAdmin, "PostgresIngress" do
  include AdminModelSpecHelper

  before do
    @instance = create_postgres_ingress
    admin_account_setup_and_login
  end

  it "displays the PostgresIngress instance page correctly" do
    click_link "PostgresIngress"
    expect(page.status_code).to eq 200
    expect(page.title).to eq "Ubicloud Admin - PostgresIngress"

    click_link @instance.admin_label
    expect(page.status_code).to eq 200
    expect(page.title).to eq "Ubicloud Admin - PostgresIngress #{@instance.ubid}"
  end
end
