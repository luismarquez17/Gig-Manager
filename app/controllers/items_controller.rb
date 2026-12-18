class ItemsController < ApplicationController
  before_action :require_leader!
  before_action -> { require_module!(:inventory) }
  before_action :set_item, only: [:show, :edit, :update, :destroy, :report_damage]

  def index
    @radar_service = WarehouseRadarService.new(company: current_company)
    @radar = @radar_service.summary
    @items = filter_items_scope

    # Eager-load physical units & active scans for live status pills without N+1 queries
    @items = @items.includes(:inventory_items).order(category: :asc, name: :asc)
    @upcoming_gigs = current_company.gigs.includes(:client).where("date >= ?", Date.today - 1.day).order(date: :asc).limit(30)
  end

  def assign_to_gig
    gig = current_company.gigs.find(params[:gig_id])
    quantities = params[:quantities]&.to_unsafe_h || {}
    assigned_count = 0

    ActiveRecord::Base.transaction do
      quantities.each do |item_id, raw_qty|
        qty = raw_qty.to_i
        next if qty <= 0

        item = current_company.items.find_by(id: item_id)
        next unless item

        gig_item = gig.gig_items.find_or_initialize_by(item_id: item.id)
        gig_item.quantity = gig_item.new_record? ? qty : (gig_item.quantity.to_i + qty)
        gig_item.save!
        assigned_count += 1
      end
    end

    if assigned_count > 0
      redirect_to gig_path(gig, anchor: "inventory-checklist"),
                  notice: "✅ Se asignaron #{assigned_count} equipo(s) al checklist de #{gig.client_display_name} (#{gig.date&.strftime('%d/%m/%Y')})."
    else
      redirect_to items_path, alert: "⚠️ Selecciona al menos 1 equipo con cantidad mayor a 0 para asignar al evento."
    end
  rescue ActiveRecord::RecordNotFound
    redirect_to items_path, alert: "⚠️ No se encontró el evento seleccionado."
  end

  def qr_labels
    @size = params[:size] == "compact" ? "compact" : "standard"
    @label_scope = params[:scope] == "master_only" ? "master_only" : "all_units"

    @items = if params[:id].present?
      [current_company.items.includes(:inventory_items).find(params[:id])]
    else
      filter_items_scope.includes(:inventory_items).order(category: :asc, name: :asc).to_a
    end

    @items.each do |it|
      it.ensure_qr_token
      it.save!(validate: false) if it.changed?
      it.inventory_items.each do |unit|
        unit.ensure_qr_token
        unit.save!(validate: false) if unit.changed?
      end
    end

    render layout: false
  end

  def show
    @units = @item.inventory_items.includes(gig_item_scans: { gig_item: { gig: :client } }).order(id: :asc)
  end

  def new
    @item = current_company.items.build
  end

  def create
    handle_sub_categories
    attrs = build_item_attributes_with_photos
    @item = current_company.items.build(attrs)
    @item.status ||= "Excelente"

    if @item.save
      if params[:from_shopping_item].present?
        redirect_to shopping_items_path,
          notice: "📦 ¡\"#{@item.name}\" añadido al inventario exitosamente! Ya está disponible para tus próximos gigs. 🎉"
      else
        redirect_to items_path, notice: "Equipo registrado exitosamente."
      end
    else
      render :new, status: :unprocessable_entity
    end
  end

  def edit
  end

  def update
    handle_sub_categories
    attrs = build_item_attributes_with_photos

    if @item.update(attrs)
      redirect_to item_path(@item), notice: "Equipo actualizado correctamente."
    else
      render :edit, status: :unprocessable_entity
    end
  end

  def destroy
    @item.destroy
    redirect_to items_path, notice: "Equipo eliminado."
  end

  def report_damage
    description = params[:description].presence || "Reportado como dañado desde el inventario"
    inventory_item_id = params[:inventory_item_id]

    ii = if inventory_item_id.present?
           @item.inventory_items.find_by(id: inventory_item_id)
         else
           @item.inventory_items.where(status: :available).first || @item.inventory_items.first
         end

    if ii.nil?
      respond_to do |format|
        format.html { redirect_back fallback_location: items_path, alert: "No hay unidades disponibles en inventario para este equipo." }
        format.json { render json: { success: false, error: "No hay unidades disponibles en inventario para este equipo." }, status: :unprocessable_entity }
      end
      return
    end

    MaintenanceRecord.create!(
      item: @item,
      inventory_item: ii,
      status: :pending,
      description: description,
      started_at: Date.today,
      cost: 0.0
    )

    respond_to do |format|
      format.html { redirect_back fallback_location: items_path, notice: "🛠️ ¡Daño reportado! \"#{@item.name}\" ha sido enviado al Taller para su actualización." }
      format.json { render json: { success: true, message: "🛠️ \"#{@item.name}\" enviado al Taller." } }
    end
  end

  private

  def set_item
    @item = current_company.items.find(params[:id])
  end

  def filter_items_scope
    scope = current_company.items

    if params[:query].present?
      scope = scope.where("name ILIKE :q OR sub_category ILIKE :q OR storage_location ILIKE :q", q: "%#{params[:query]}%")
    end

    if params[:category].present?
      scope = scope.where(category: params[:category])
    end

    if params[:status].present?
      scope = scope.where(status: params[:status])
    end

    if params[:radar].present?
      @radar_service ||= WarehouseRadarService.new(company: current_company)
      ids = @radar_service.item_ids_for_filter(params[:radar])
      scope = ids.nil? ? scope : scope.where(id: ids.presence || [-1])
    end

    scope
  end

  def build_item_attributes_with_photos
    raw_item = params[:item] || {}
    image_upload = raw_item[:image_upload]
    packing_upload = raw_item[:packing_photo_upload]
    remove_image = raw_item[:remove_image] == "1"
    remove_packing = raw_item[:remove_packing_photo] == "1"

    attrs = item_params.to_h

    if remove_image
      attrs["image_base64"] = nil
    elsif image_upload.respond_to?(:read)
      encoded = Base64ImageEncoder.encode(
        image_upload.read,
        content_type: image_upload.content_type,
        max_dimension: 900,
        quality: 75
      )
      attrs["image_base64"] = encoded if encoded.present?
    end

    if remove_packing
      attrs["packing_photo_base64"] = nil
    elsif packing_upload.respond_to?(:read)
      encoded = Base64ImageEncoder.encode(
        packing_upload.read,
        content_type: packing_upload.content_type,
        max_dimension: 900,
        quality: 75
      )
      attrs["packing_photo_base64"] = encoded if encoded.present?
    end

    attrs
  end

  def handle_sub_categories
    return if params[:item].blank?

    # Asignamos el valor de los selects dinámicos a la columna real sub_category
    if params[:item][:sub_category_cable].present?
      params[:item][:sub_category] = params[:item][:sub_category_cable]
    elsif params[:item][:sub_category_light].present?
      params[:item][:sub_category] = params[:item][:sub_category_light]
    end

    # Limpiamos los parámetros virtuales para que no den error al guardar/actualizar
    params[:item].delete(:sub_category_cable)
    params[:item].delete(:sub_category_light)
  end

  def item_params
    params.require(:item).permit(
      :name,
      :category,
      :sub_category,
      :status,
      :quantity,
      :notes,
      :storage_location,
      :sub_category_cable,
      :sub_category_light
    )
  end
end