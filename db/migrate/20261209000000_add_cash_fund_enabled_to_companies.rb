class AddCashFundEnabledToCompanies < ActiveRecord::Migration[7.1]
  def change
    add_column :companies, :cash_fund_enabled, :boolean, default: false, null: false
  end
end
