# frozen_string_literal: true

class StaffCombo < ApplicationRecord
  include TenantScoped

  has_many :staff_combo_members, dependent: :destroy
  has_many :users, through: :staff_combo_members

  validates :name, presence: true, uniqueness: { scope: :company_id, case_sensitive: false }

  def total_agreed_amount
    staff_combo_members.sum(:agreed_amount).to_f.round(2)
  end

  def as_json_payload
    {
      id: id,
      name: name,
      total_agreed: total_agreed_amount,
      members_count: staff_combo_members.size,
      members: staff_combo_members.includes(:user).map do |m|
        {
          user_id: m.user_id,
          name: m.user&.display_name || "Trabajador",
          role: m.user&.role.to_s.capitalize,
          is_eventual: m.user&.eventual? || false,
          agreed_amount: m.agreed_amount.to_f.round(2)
        }
      end
    }
  end
end
