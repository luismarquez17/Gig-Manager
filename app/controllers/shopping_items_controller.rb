class ShoppingItemsController < ApplicationController
  before_action :require_leader!
  before_action -> { require_module!(:shopping_list) }
  before_action :set_shopping_item, only: [:edit, :update, :destroy, :toggle_purchased, :add_to_inventory, :increment_inventory]


  def index
    @shopping_items = current_company.shopping_items.includes(:reinvestment_goal)

    # Filtros
    @shopping_items = @shopping_items.where(status: params[:status]) if params[:status].present?
    @shopping_items = @shopping_items.where(priority: params[:priority]) if params[:priority].present?
    @shopping_items = @shopping_items.where(category: params[:category]) if params[:category].present?
    @shopping_items = @shopping_items.where(reinvestment_goal_id: params[:reinvestment_goal_id]) if params[:reinvestment_goal_id].present?

    @shopping_items = @shopping_items.pending_first

    # Stats
    @total_count       = current_company.shopping_items.count
    @pending_count     = current_company.shopping_items.pending.count
    @purchased_count   = current_company.shopping_items.purchased.count
    @total_estimated   = current_company.shopping_items.pending.sum(:estimated_price).to_f
    @total_estimated_bs = 0.0

    @categories = ShoppingItem::CATEGORIES
    @goals = current_company.reinvestment_goals.active.order(priority: :desc)
    @recommendation_service = GoalRecommendationService.new(company: current_company) rescue nil
    @smart_recommendations = (@recommendation_service&.smart_recommendations rescue [])
  end

  def new
    @shopping_item = current_company.shopping_items.build(currency: 'USD', reinvestment_goal_id: params[:reinvestment_goal_id], quantity: 1)
    @categories = ShoppingItem::CATEGORIES
    @goals = current_company.reinvestment_goals.active.order(priority: :desc)
  end

  def create
    @shopping_item = current_company.shopping_items.build(shopping_item_params)
    @shopping_item.currency = 'USD'

    if @shopping_item.save
      redirect_to shopping_items_path, notice: "✅ Ítem agregado a la lista de compras."
    else
      @categories = ShoppingItem::CATEGORIES
      @goals = current_company.reinvestment_goals.active.order(priority: :desc)
      render :new, status: :unprocessable_entity
    end
  end

  def edit
    @categories = ShoppingItem::CATEGORIES
    @goals = current_company.reinvestment_goals.active.order(priority: :desc)
  end

  def update
    if @shopping_item.update(shopping_item_params)
      redirect_to shopping_items_path, notice: "✏️ Ítem actualizado correctamente."
    else
      @categories = ShoppingItem::CATEGORIES
      @goals = current_company.reinvestment_goals.active.order(priority: :desc)
      render :edit, status: :unprocessable_entity
    end
  end

  def destroy
    @shopping_item.destroy
    redirect_to shopping_items_path, notice: "🗑️ Ítem eliminado de la lista."
  end

  def toggle_purchased
    if @shopping_item.pending?
      @shopping_item.update!(status: :purchased)
      # Redirigir a la página de "¿Añadir al inventario?"
      redirect_to add_to_inventory_shopping_item_path(@shopping_item)
    else
      @shopping_item.update!(status: :pending)
      redirect_to shopping_items_path, notice: "↩️ \"#{@shopping_item.name}\" marcado como pendiente."
    end
  end

  def add_to_inventory
    # Sugerencia automática por nombre dentro de la empresa
    @suggested_item = current_company.items.where("unaccent(name) ILIKE unaccent(?)", @shopping_item.name.strip).first

    # Lista completa del inventario para que el usuario elija manualmente
    @all_items = current_company.items.order(:category, :name)

    # Formulario pre-llenado para el caso de crear uno nuevo
    @item = current_company.items.build(
      name:     @shopping_item.name,
      category: map_category(@shopping_item.category),
      status:   "Excelente",
      quantity: @shopping_item.quantity.presence || 1
    )
  end

  # Suma 1 unidad a un ítem de inventario existente
  def increment_inventory
    amount = (params[:amount].presence || @shopping_item.quantity.presence || 1).to_i
    existing_item = current_company.items.find(params[:item_id])
    new_quantity = (existing_item.quantity || 0) + amount
    existing_item.update!(quantity: new_quantity)
    redirect_to shopping_items_path,
      notice: "📦 Se añadió #{amount} unidad#{'es' if amount > 1} de \"#{existing_item.name}\" al inventario. Ahora tiene #{new_quantity} en total. 🎉"
  end

  private

  def set_shopping_item
    @shopping_item = current_company.shopping_items.find(params[:id])
  end


  def shopping_item_params
    params.require(:shopping_item).permit(
      :name, :category, :reason, :purpose,
      :estimated_price, :currency, :priority, :status, :notes,
      :reinvestment_goal_id, :quantity, :unit_price, :image, :image_base64
    )
  end

  # Mapea categorías del carrito a las categorías del inventario
  def map_category(shopping_category)
    mapping = {
      "Cables"             => "Cables",
      "Micrófonos"         => "Microfonos",
      "Iluminación"        => "Luces",
      "Audio / Mezcla"     => "Consolas",
      "Instrumentos"       => "Bajos",
      "Accesorios"         => "Accesorios",
      "Transporte / Carga" => "Estructuras",
      "Energía / Corriente" => "Accesorios",
      "Herramientas"       => "Accesorios",
      "Otros"              => nil
    }
    mapping[shopping_category]
  end
end

