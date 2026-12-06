class InventoryItem < ApplicationRecord
  belongs_to :item, touch: true
  has_many :maintenance_records, dependent: :nullify
  has_many :gig_item_scans, dependent: :destroy

  enum :status, {
    available: 'available',
    damaged: 'damaged',
    maintenance: 'maintenance'
  }, default: :available

  validates :status, presence: true
  before_validation :ensure_qr_token

  after_save :sync_parent_status
  after_destroy :sync_parent_status

  def ensure_qr_token
    return if qr_token.present?

    loop do
      candidate = "GMU-#{SecureRandom.alphanumeric(8).upcase}"
      unless InventoryItem.unscoped.exists?(qr_token: candidate)
        self.qr_token = candidate
        break
      end
    end
  end

  def unit_number
    return 1 unless item

    ordered_ids = item.inventory_items.order(:id).pluck(:id)
    idx = ordered_ids.index(id)
    idx ? idx + 1 : 1
  end

  def display_label
    base = "#{item&.name} · Unidad ##{unit_number}"
    serial_number.present? ? "#{base} (#{serial_number})" : base
  end

  def effective_location
    storage_location.presence || item&.storage_location
  end

  def qr_svg(module_px: 4)
    ensure_qr_token
    QrSvgGenerator.svg_for(qr_token, module_px: module_px)
  end

  STATUS_LABELS = {
    "available" => "Disponible",
    "damaged" => "Dañado",
    "maintenance" => "En Mantenimiento"
  }.freeze

  def status_i18n_label
    STATUS_LABELS[status] || status.to_s.humanize
  end

  def active_out_scan
    gig_item_scans.currently_out.includes(gig_item: { gig: :client }).order(loaded_at: :desc).first
  end

  private

  def sync_parent_status
    item.sync_status_from_inventory!
  end
end
