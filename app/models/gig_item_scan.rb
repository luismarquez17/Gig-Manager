# frozen_string_literal: true

class GigItemScan < ApplicationRecord
  belongs_to :gig_item
  belongs_to :inventory_item
  belongs_to :loaded_by, class_name: "User", optional: true
  belongs_to :returned_by, class_name: "User", optional: true

  scope :loaded_units, -> { where.not(loaded_at: nil) }
  scope :returned_units, -> { where.not(returned_at: nil) }
  scope :currently_out, -> { where.not(loaded_at: nil).where(returned_at: nil) }

  validates :inventory_item_id, uniqueness: { scope: :gig_item_id, message: "ya fue escaneada en este checklist" }
  validate :inventory_item_matches_gig_item

  private

  def inventory_item_matches_gig_item
    return if gig_item.blank? || inventory_item.blank?

    if inventory_item.item_id != gig_item.item_id
      errors.add(:inventory_item, "no corresponde al equipo #{gig_item.item&.name}")
    end
  end
end
