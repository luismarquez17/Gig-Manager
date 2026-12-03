# frozen_string_literal: true

class StaffComboMember < ApplicationRecord
  belongs_to :staff_combo
  belongs_to :user

  validates :agreed_amount, numericality: { greater_than_or_equal_to: 0 }
  validates :user_id, uniqueness: { scope: :staff_combo_id }
end
