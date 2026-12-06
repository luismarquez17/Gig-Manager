# frozen_string_literal: true

class InventoryScansController < ApplicationController
  before_action :require_staff_or_leader!
  before_action -> { require_module!(:inventory) }

  # Universal QR/Serial lookup from Inventory or quick inspection
  def lookup
    code = params[:code].to_s.strip
    resolution = Item.resolve_qr_code(current_company, code)

    unless resolution
      render json: {
        success: false,
        status: "not_found",
        message: "No encontramos ningún equipo en tu inventario con el código \"#{code}\"."
      }, status: :not_found
      return
    end

    render json: { success: true, status: "found" }.merge(serialize_subject(resolution))
  end

  # Live Load-In / Return QR scanner action bound to a specific Gig
  def scan_gig
    @gig = current_company.gigs.find(params[:gig_id].presence || params[:id])
    unless leader_or_superadmin? || current_user.assigned_gigs.include?(@gig)
      render json: { success: false, status: "forbidden", message: "No tienes permiso para operar la logística de este evento." }, status: :forbidden
      return
    end

    code = params[:code].to_s.strip
    mode = params[:mode].to_s == "return" ? "return" : "load"
    allow_unlisted = ActiveModel::Type::Boolean.new.cast(params[:allow_unlisted])

    resolution = Item.resolve_qr_code(current_company, code)
    unless resolution
      render json: {
        success: false,
        status: "not_found",
        message: "Código QR \"#{code}\" no encontrado en el inventario de #{current_company.name}."
      }, status: :not_found
      return
    end

    item = resolution[:item]
    unit = resolution[:inventory_item]
    subject = serialize_subject(resolution)

    @gig_item = @gig.gig_items.find_by(item_id: item.id)

    if @gig_item.nil?
      if mode == "load" && allow_unlisted && leader_or_superadmin?
        @gig_item = @gig.gig_items.create!(item: item, quantity: 1)
      else
        same_day_gigs = conflicting_gigs_on_date(@gig, item)
        render json: {
          success: false,
          status: "not_in_checklist",
          can_add_as_leader: leader_or_superadmin? && mode == "load",
          conflicting_gigs: same_day_gigs,
          message: build_unlisted_message(item, same_day_gigs)
        }.merge(subject), status: :unprocessable_entity
        return
      end
    end

    if mode == "load"
      handle_load_scan(item, unit, subject)
    else
      handle_return_scan(item, unit, subject)
    end
  end

  private

  def leader_or_superadmin?
    current_user.leader? || current_user.superadmin?
  end

  def handle_load_scan(item, unit, subject)
    if unit.present?
      if unit.damaged? || unit.maintenance?
        render json: {
          success: false,
          status: "blocked_damaged",
          message: "⚠️ La unidad ##{unit.unit_number} de #{item.name} está marcada en estado \"#{unit.status_i18n_label}\" y no debe cargarse."
        }.merge(subject), status: :unprocessable_entity
        return
      end

      other_out = unit.gig_item_scans.currently_out.where.not(gig_item_id: @gig_item.id).includes(gig_item: { gig: :client }).first
      if other_out
        other_gig = other_out.gig_item.gig
        render json: {
          success: false,
          status: "conflict_other_gig",
          message: "🚨 ¡Alerta! Esta unidad sigue marcada como cargada en \"#{other_gig.client_display_name}\" (#{other_gig.date&.strftime('%d/%m/%Y')}) sin retorno confirmado."
        }.merge(subject), status: :unprocessable_entity
        return
      end

      existing_scan = @gig_item.gig_item_scans.find_by(inventory_item_id: unit.id)
      if existing_scan&.loaded_at.present?
        render json: {
          success: false,
          status: "already_scanned",
          message: "ℹ️ Unidad ##{unit.unit_number} (#{unit.qr_token}) ya fue escaneada en este evento. No se duplicó.",
          gig_item: serialize_gig_item(@gig_item)
        }.merge(subject), status: :unprocessable_entity
        return
      end

      if @gig_item.loaded_quantity >= @gig_item.quantity
        render json: {
          success: false,
          status: "over_limit",
          message: "✅ Ya cargaste las #{@gig_item.quantity} unidades solicitadas de #{item.name}.",
          gig_item: serialize_gig_item(@gig_item)
        }.merge(subject), status: :unprocessable_entity
        return
      end

      ActiveRecord::Base.transaction do
        scan = existing_scan || @gig_item.gig_item_scans.build(inventory_item: unit)
        scan.loaded_at = Time.current
        scan.loaded_by = current_user
        scan.save!

        new_loaded = [[@gig_item.loaded_quantity + 1, @gig_item.gig_item_scans.loaded_units.count].max, @gig_item.quantity].min
        @gig_item.update!(loaded_quantity: new_loaded)
      end

      render json: {
        success: true,
        status: "loaded",
        mode: "load",
        message: "✅ Cargada Unidad ##{unit.unit_number} de #{item.name} (#{@gig_item.loaded_quantity}/#{@gig_item.quantity}).",
        gig_item: serialize_gig_item(@gig_item)
      }.merge(subject)
    else
      if item.available_count <= 0
        render json: {
          success: false,
          status: "blocked_damaged",
          message: "⚠️ #{item.name} no tiene unidades disponibles en buen estado para cargar."
        }.merge(subject), status: :unprocessable_entity
        return
      end

      if @gig_item.loaded_quantity >= @gig_item.quantity
        render json: {
          success: false,
          status: "over_limit",
          message: "✅ Ya cargaste las #{@gig_item.quantity} unidades solicitadas de #{item.name}.",
          gig_item: serialize_gig_item(@gig_item)
        }.merge(subject), status: :unprocessable_entity
        return
      end

      @gig_item.update!(loaded_quantity: @gig_item.loaded_quantity + 1)

      render json: {
        success: true,
        status: "loaded",
        mode: "load",
        message: "✅ +1 #{item.name} cargado por QR general (#{@gig_item.loaded_quantity}/#{@gig_item.quantity}).",
        gig_item: serialize_gig_item(@gig_item)
      }.merge(subject)
    end
  end

  def handle_return_scan(item, unit, subject)
    if @gig_item.loaded_quantity <= 0
      render json: {
        success: false,
        status: "not_loaded",
        message: "⚠️ No se registró carga previa de #{item.name} en este evento."
      }.merge(subject), status: :unprocessable_entity
      return
    end

    if unit.present?
      scan = @gig_item.gig_item_scans.find_by(inventory_item_id: unit.id)

      if scan&.returned_at.present?
        render json: {
          success: false,
          status: "already_returned",
          message: "ℹ️ Unidad ##{unit.unit_number} (#{unit.qr_token}) ya había sido marcada como devuelta.",
          gig_item: serialize_gig_item(@gig_item)
        }.merge(subject), status: :unprocessable_entity
        return
      end

      if @gig_item.returned_quantity >= @gig_item.loaded_quantity
        render json: {
          success: false,
          status: "over_limit",
          message: "✅ Todas las unidades cargadas de #{item.name} ya fueron devueltas.",
          gig_item: serialize_gig_item(@gig_item)
        }.merge(subject), status: :unprocessable_entity
        return
      end

      ActiveRecord::Base.transaction do
        scan ||= @gig_item.gig_item_scans.build(inventory_item: unit, loaded_at: Time.current, loaded_by: current_user)
        scan.returned_at = Time.current
        scan.returned_by = current_user
        scan.save!

        new_returned = [[@gig_item.returned_quantity + 1, @gig_item.gig_item_scans.returned_units.count].max, @gig_item.loaded_quantity].min
        @gig_item.update!(returned_quantity: new_returned)
      end

      render json: {
        success: true,
        status: "returned",
        mode: "return",
        message: "↩️ Retornada Unidad ##{unit.unit_number} de #{item.name} (#{@gig_item.returned_quantity}/#{@gig_item.loaded_quantity}).",
        gig_item: serialize_gig_item(@gig_item)
      }.merge(subject)
    else
      if @gig_item.returned_quantity >= @gig_item.loaded_quantity
        render json: {
          success: false,
          status: "over_limit",
          message: "✅ Todas las unidades cargadas de #{item.name} ya fueron retornadas.",
          gig_item: serialize_gig_item(@gig_item)
        }.merge(subject), status: :unprocessable_entity
        return
      end

      @gig_item.update!(returned_quantity: @gig_item.returned_quantity + 1)

      render json: {
        success: true,
        status: "returned",
        mode: "return",
        message: "↩️ +1 #{item.name} retornado por QR general (#{@gig_item.returned_quantity}/#{@gig_item.loaded_quantity}).",
        gig_item: serialize_gig_item(@gig_item)
      }.merge(subject)
    end
  end

  def conflicting_gigs_on_date(current_gig, item)
    return [] if current_gig.date.blank?

    GigItem.joins(:gig)
      .includes(gig: :client)
      .where(item_id: item.id)
      .where.not(gig_id: current_gig.id)
      .where(gigs: { company_id: current_company.id, date: current_gig.date })
      .map { |gi| { id: gi.gig_id, name: gi.gig.client_display_name, quantity: gi.quantity } }
  end

  def build_unlisted_message(item, same_day_gigs)
    if same_day_gigs.any?
      names = same_day_gigs.map { |g| "#{g[:name]} (x#{g[:quantity]})" }.join(", ")
      "⚠️ \"#{item.name}\" NO está en la lista de este evento y está reservado hoy en: #{names}."
    else
      "⚠️ \"#{item.name}\" no está agregado en el checklist de este evento."
    end
  end

  def serialize_gig_item(gi)
    {
      id: gi.id,
      item_id: gi.item_id,
      quantity: gi.quantity,
      loaded_quantity: gi.loaded_quantity,
      returned_quantity: gi.returned_quantity,
      discrepancy: gi.discrepancy?,
      units_out: gi.scanned_units_out.map { |u| { id: u.id, unit_number: u.unit_number, serial_number: u.serial_number, qr_token: u.qr_token } },
      units_loaded: gi.scanned_units_loaded.map { |u| { id: u.id, unit_number: u.unit_number, serial_number: u.serial_number, qr_token: u.qr_token } }
    }
  end

  def serialize_subject(resolution)
    item = resolution[:item]
    unit = resolution[:inventory_item]

    active_scan = unit ? unit.active_out_scan : nil
    upcoming = if @gig.nil?
      GigItem.joins(:gig)
        .includes(gig: :client)
        .where(item_id: item.id, gigs: { company_id: current_company.id })
        .where("gigs.date >= ?", Date.current)
        .order("gigs.date ASC")
        .limit(4)
        .map { |gi| { gig_id: gi.gig_id, client: gi.gig.client_display_name, date: gi.gig.date&.strftime("%d/%m/%Y"), quantity: gi.quantity } }
    else
      []
    end

    {
      kind: resolution[:kind].to_s,
      code: unit ? unit.qr_token : item.qr_token,
      item_id: item.id,
      item_url: leader_or_superadmin? ? item_path(item) : nil,
      item_name: item.name,
      category: item.category,
      sub_category: item.sub_category,
      item_status: item.status,
      storage_location: (unit&.effective_location || item.storage_location),
      available_count: item.available_count,
      total_count: item.total_count,
      in_field_count: item.in_field_count,
      image_base64: item.image_base64,
      packing_photo_base64: item.packing_photo_base64,
      notes: item.notes,
      inventory_item_id: unit&.id,
      unit_number: unit&.unit_number,
      serial_number: unit&.serial_number,
      unit_status: unit&.status,
      unit_status_label: unit&.status_i18n_label,
      unit_notes: unit&.notes,
      active_out_gig: active_scan ? {
        gig_id: active_scan.gig_item.gig_id,
        client: active_scan.gig_item.gig.client_display_name,
        date: active_scan.gig_item.gig.date&.strftime("%d/%m/%Y")
      } : nil,
      upcoming_gigs: upcoming
    }
  end
end
