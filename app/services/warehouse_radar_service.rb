# frozen_string_literal: true

# Computes live warehouse radar metrics for a company in batched queries:
# equipment currently out in shows, pending returns, next-7-days stock conflicts,
# and physical unit health.
class WarehouseRadarService
  def initialize(company:, today: Date.current)
    @company = company
    @today = today
  end

  def summary
    @summary ||= build_summary
  end

  def item_ids_for_filter(filter_key)
    case filter_key.to_s
    when "in_field"
      summary[:in_field_item_ids]
    when "pending_returns"
      summary[:pending_return_item_ids]
    when "risk"
      summary[:risk_item_ids]
    when "damaged"
      summary[:broken_item_ids]
    else
      nil
    end
  end

  private

  def build_summary
    return empty_summary unless @company

    items = @company.items.includes(:inventory_items).to_a
    item_by_id = items.index_by(&:id)

    all_units = items.flat_map(&:inventory_items)
    total_units = all_units.size
    available_units = all_units.count(&:available?)
    damaged_units = all_units.count(&:damaged?)
    maintenance_units = all_units.count(&:maintenance?)

    # Items physically loaded in shows that haven't been fully returned yet
    out_gig_items = GigItem
      .joins(:gig)
      .includes(:item, gig: [:client, { staff_assignments: :user }])
      .where(gigs: { company_id: @company.id })
      .where("gig_items.loaded_quantity > gig_items.returned_quantity")
      .to_a

    # Also track items scheduled for gigs happening today even if not yet loaded
    today_gig_items = GigItem
      .joins(:gig)
      .includes(:item, gig: [:client, { staff_assignments: :user }])
      .where(gigs: { company_id: @company.id, date: @today })
      .to_a

    in_field_by_item = Hash.new(0)
    out_gig_items.each do |gi|
      diff = [gi.loaded_quantity - gi.returned_quantity, 0].max
      in_field_by_item[gi.item_id] += diff if diff.positive?
    end

    pending_return_gig_items = out_gig_items.select { |gi| gi.gig&.date.present? && gi.gig.date <= @today }
    pending_returns_by_gig = pending_return_gig_items.group_by(&:gig).map do |gig, rows|
      missing_units = rows.sum { |r| [r.loaded_quantity - r.returned_quantity, 0].max }
      {
        gig: gig,
        overdue: gig.date < @today,
        missing_units: missing_units,
        items: rows
      }
    end.sort_by { |entry| entry[:gig].date || @today }

    in_field_gigs = out_gig_items.group_by(&:gig).map do |gig, rows|
      {
        gig: gig,
        units_out: rows.sum { |r| [r.loaded_quantity - r.returned_quantity, 0].max },
        staff_names: gig.staff_assignments.map { |sa| sa.user&.display_name }.compact.uniq,
        items: rows
      }
    end

    # Upcoming 7-day stock risks (demand across gigs on same date > healthy stock)
    horizon_end = @today + 7.days
    upcoming_rows = GigItem
      .joins(:gig)
      .includes(:gig)
      .where(gigs: { company_id: @company.id, date: @today..horizon_end })
      .to_a

    upcoming_risks = []
    upcoming_rows.group_by { |row| row.gig.date }.each do |date, rows_on_date|
      rows_on_date.group_by(&:item_id).each do |item_id, item_rows|
        item = item_by_id[item_id]
        next unless item

        requested = item_rows.sum(&:quantity)
        healthy = item.available_count
        next unless requested > healthy

        upcoming_risks << {
          date: date,
          item: item,
          requested: requested,
          available: healthy,
          missing: requested - healthy,
          gigs: item_rows.map(&:gig).uniq
        }
      end
    end
    upcoming_risks.sort_by! { |r| [r[:date], -r[:missing]] }

    broken_items = items.select { |it| it.damaged_count.positive? || it.maintenance_count.positive? || it.status == "Dañado" }
    healthy_or_total = total_units.positive? ? total_units : items.size
    operational_pct = if total_units.positive?
      ((available_units.to_f / total_units) * 100).round
    elsif items.any?
      ((items.count { |it| it.status != "Dañado" }.to_f / items.size) * 100).round
    else
      100
    end

    today_item_ids = today_gig_items.map(&:item_id)
    in_field_item_ids = (in_field_by_item.keys + today_item_ids).uniq

    {
      total_items: items.size,
      total_units: total_units,
      available_units: available_units,
      damaged_units: damaged_units,
      maintenance_units: maintenance_units,
      in_field_units: in_field_by_item.values.sum,
      in_field_by_item: in_field_by_item,
      in_field_gigs: in_field_gigs,
      in_field_item_ids: in_field_item_ids,
      today_gigs_count: today_gig_items.map(&:gig_id).uniq.size,
      pending_return_gigs: pending_returns_by_gig,
      pending_return_units: pending_returns_by_gig.sum { |e| e[:missing_units] },
      pending_return_item_ids: pending_return_gig_items.map(&:item_id).uniq,
      upcoming_risks: upcoming_risks,
      risk_item_ids: upcoming_risks.map { |r| r[:item].id }.uniq,
      broken_item_ids: broken_items.map(&:id),
      broken_items_count: broken_items.size,
      operational_pct: operational_pct,
      has_healthy_base: healthy_or_total.positive?
    }
  end

  def empty_summary
    {
      total_items: 0, total_units: 0, available_units: 0, damaged_units: 0,
      maintenance_units: 0, in_field_units: 0, in_field_by_item: {},
      in_field_gigs: [], in_field_item_ids: [], today_gigs_count: 0,
      pending_return_gigs: [], pending_return_units: 0, pending_return_item_ids: [],
      upcoming_risks: [], risk_item_ids: [], broken_item_ids: [],
      broken_items_count: 0, operational_pct: 100, has_healthy_base: false
    }
  end
end
