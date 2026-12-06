class User < ApplicationRecord
  # Include default devise modules. Others available are:
  # :confirmable, :lockable, :timeoutable, :trackable and :omniauthable
  devise :database_authenticatable, :registerable,
         :recoverable, :rememberable, :validatable,
         :omniauthable, omniauth_providers: [:google_oauth2]

  enum role: { client: 0, staff: 1, leader: 2, musician: 3, superadmin: 4 }

  scope :workers, -> {
    tenant = ::ActsAsTenant.current_tenant || Current.company
    base_scope = where(role: [:staff, :leader, :musician, :superadmin])
    tenant.present? ? base_scope.where(company_id: tenant.id) : base_scope
  }
  scope :eventual, -> { where(is_eventual: true) }
  scope :registered, -> { where(is_eventual: false) }
  scope :without_avatar_base64, -> { select(column_names - ["avatar_base64"]) }

  def eventual?
    is_eventual == true
  end

  def placeholder_email?
    email.to_s.end_with?('@eventual.gigmanager.local')
  end

  def leader?
    super || superadmin?
  end

  def musician?
    super || superadmin?
  end

  def staff?
    super || superadmin?
  end



  belongs_to :company, optional: true
  belongs_to :client, optional: true

  attr_accessor :company_name_input, :selected_modules_input, :selected_plan_input

  before_validation :assign_default_company, on: :create

  has_one_attached :avatar

  has_many :staff_assignments, dependent: :destroy
  has_many :assigned_gigs, through: :staff_assignments, source: :gig
  has_many :employee_payments, dependent: :nullify
  has_many :notification_reads, dependent: :destroy
  has_many :sent_notifications, class_name: 'AppNotification', foreign_key: 'sender_id', dependent: :nullify
  has_many :received_notifications, class_name: 'AppNotification', foreign_key: 'recipient_id', dependent: :nullify

  def app_notifications
    return AppNotification.none unless company_id.present?
    AppNotification.where(company_id: company_id).for_user(self).recent_first
  end

  def unread_notifications_count
    return 0 unless company_id.present?
    app_notifications.unread_by(self).count
  end

  def normalized_tour_state
    raw = (has_attribute?(:tour_state) && tour_state.is_a?(Hash)) ? tour_state : {}
    {
      "completed_areas" => Array(raw["completed_areas"]).map(&:to_s).reject(&:blank?).uniq,
      "dismissed_areas" => Array(raw["dismissed_areas"]).map(&:to_s).reject(&:blank?).uniq,
      "disabled" => raw["disabled"] == true
    }
  end

  def record_tour_action!(action_type, area_key = nil)
    state = normalized_tour_state
    clean_area = area_key.to_s.strip

    case action_type.to_s
    when "complete_area"
      if clean_area.present?
        state["completed_areas"] = (state["completed_areas"] + [clean_area]).uniq
        state["dismissed_areas"] = state["dismissed_areas"] - [clean_area]
      end
    when "dismiss_area"
      if clean_area.present?
        state["dismissed_areas"] = (state["dismissed_areas"] + [clean_area]).uniq
      end
    when "disable_all"
      state["disabled"] = true
    when "enable_all"
      state["disabled"] = false
    when "reset_all"
      state = { "completed_areas" => [], "dismissed_areas" => [], "disabled" => false }
    end

    update_column(:tour_state, state) if has_attribute?(:tour_state)
    state
  end

  after_create :associate_and_claim_gigs
  after_create_commit :send_welcome_email, if: -> { leader? && email.present? }
  after_save :associate_and_claim_gigs, if: -> { client_id.blank? && company_id.present? }
  before_save :sync_avatar_to_base64
  after_commit :ensure_avatar_base64_persisted, on: [:create, :update]

  def avatar_attached?
    avatar_base64.present? || (avatar.attached? && blob_exists?(avatar))
  end

  def avatar_url_or_data
    if avatar_base64.present?
      avatar_base64
    elsif avatar.attached? && blob_exists?(avatar)
      avatar
    else
      nil
    end
  end

  def display_name
    if name.present?
      name
    elsif eventual?
      "Trabajador Eventual"
    else
      email.split('@').first.capitalize
    end
  end

  def phone_number
    phone.presence || client&.phone.presence || company&.whatsapp_number.presence || company&.contact_phone.presence
  end

  def claim_account!(new_email, new_password, new_name = nil)
    self.email = new_email.to_s.strip.downcase
    self.password = new_password
    self.password_confirmation = new_password
    self.name = new_name.to_s.strip if new_name.present?
    self.is_eventual = false
    save!
  end

  def self.from_omniauth(auth, plan: nil, modules: nil)
    return nil if auth.blank?

    # 1. Buscar por provider y uid existente
    user = find_by(provider: auth.provider, uid: auth.uid)
    return user if user

    # 2. Buscar por email (para vincular cuentas ya existentes)
    auth_email = auth.info.email.to_s.downcase.strip
    user = find_by("LOWER(TRIM(email)) = ?", auth_email)
    if user
      user.provider = auth.provider
      user.uid = auth.uid
      user.name = auth.info.name if user.name.blank? && auth.info.name.present?
      user.save(validate: false)
      return user
    end

    # 3. Crear nuevo usuario si no existe
    user_name = auth.info.name.presence || auth_email.split('@').first.capitalize
    where(provider: auth.provider, uid: auth.uid).first_or_create do |new_user|
      new_user.email = auth_email
      new_user.password = Devise.friendly_token[0, 20]
      new_user.name = user_name
      new_user.selected_plan_input = plan if plan.present?
      new_user.selected_modules_input = modules if modules.present?
    end
  end

  def self.create_eventual_worker!(company:, name:, role: 'staff', phone: nil, specialty: nil)
    dummy_email = "eventual_#{SecureRandom.hex(6)}@eventual.gigmanager.local"
    dummy_pass = SecureRandom.hex(16)
    valid_role = %w[staff musician leader].include?(role.to_s) ? role.to_s : 'staff'

    create!(
      company: company,
      name: name.to_s.strip,
      role: valid_role,
      phone: phone.presence,
      specialty: specialty.presence,
      email: dummy_email,
      password: dummy_pass,
      password_confirmation: dummy_pass,
      is_eventual: true
    )
  end

  def formatted_phone_for_whatsapp
    raw_phone = phone_number
    return nil if raw_phone.blank?

    digits = raw_phone.to_s.gsub(/\D/, '')
    if digits.start_with?('0') && digits.length == 11
      "58#{digits[1..]}"
    elsif digits.length == 10 && digits.start_with?('4')
      "58#{digits}"
    else
      digits
    end
  end

  # Devuelve el número real del usuario para WhatsApp sin hacer fallback al teléfono de la empresa
  # ni aceptar números de relleno (ej. 0000000000).
  def real_whatsapp_phone
    raw = phone.presence
    return nil if raw.blank?

    digits = raw.to_s.gsub(/\D/, '')
    return nil if digits.length < 7
    return nil if digits.chars.uniq.length <= 2 || digits == '1234567890'

    if digits.start_with?('0') && digits.length == 11
      "58#{digits[1..]}"
    elsif digits.length == 10 && digits.start_with?('4')
      "58#{digits}"
    else
      digits
    end
  end

  def whatsapp_url(text: nil)
    number = formatted_phone_for_whatsapp
    return nil if number.blank?

    url = "https://wa.me/#{number}"
    url += "?text=#{ERB::Util.url_encode(text)}" if text.present?
    url
  end

  def total_agreed_amount(scoped_company = nil)
    comp = scoped_company || ::ActsAsTenant.current_tenant || Current.company || company
    sa_scope = comp ? staff_assignments.joins(:gig).where(gigs: { company_id: comp.id }) : staff_assignments
    assignment_total = sa_scope.sum(:agreed_amount).to_f
    assigned_gig_ids = sa_scope.pluck(:gig_id)

    ep_scope = comp ? comp.employee_payments.approved.where(user_id: id) : employee_payments.approved
    unassigned_payments_total = if assigned_gig_ids.empty?
      ep_scope.sum(:expected_amount).to_f
    else
      ep_scope.where("gig_id IS NULL OR gig_id NOT IN (?)", assigned_gig_ids).sum(:expected_amount).to_f
    end

    assignment_total + unassigned_payments_total
  end

  def past_agreed_amount(scoped_company = nil)
    comp = scoped_company || ::ActsAsTenant.current_tenant || Current.company || company
    sa_scope = staff_assignments.joins(:gig).where("gigs.date IS NOT NULL AND gigs.date <= ?", Date.current)
    sa_scope = sa_scope.where(gigs: { company_id: comp.id }) if comp
    assignment_total = sa_scope.sum(:agreed_amount).to_f
    assigned_gig_ids = sa_scope.pluck(:gig_id)

    ep_scope = comp ? comp.employee_payments.approved.where(user_id: id) : employee_payments.approved
    unassigned_payments_total = if assigned_gig_ids.empty?
      ep_scope.sum(:expected_amount).to_f
    else
      ep_scope.joins("LEFT JOIN gigs ON gigs.id = employee_payments.gig_id")
        .where("employee_payments.gig_id IS NULL OR (employee_payments.gig_id NOT IN (?) AND gigs.date IS NOT NULL AND gigs.date <= ?)", assigned_gig_ids, Date.current)
        .sum(:expected_amount).to_f
    end

    assignment_total + unassigned_payments_total
  end

  def total_paid_amount(scoped_company = nil)
    comp = scoped_company || ::ActsAsTenant.current_tenant || Current.company || company
    base = comp ? comp.employee_payments.approved.where(user_id: id) : employee_payments.approved
    base.where("payment_method IS NULL OR payment_method != 'Ajuste contable'").sum(:amount).to_f
  end

  def total_pending_approval_amount(scoped_company = nil)
    comp = scoped_company || ::ActsAsTenant.current_tenant || Current.company || company
    ep_scope = comp ? comp.employee_payments.pending_approval.where(user_id: id) : employee_payments.pending_approval
    ep_scope.sum(:amount).to_f
  end

  def pending_balance(scoped_company = nil)
    comp = scoped_company || ::ActsAsTenant.current_tenant || Current.company || company
    w_payments = comp ? comp.employee_payments.approved.where(user_id: id).to_a : employee_payments.approved.to_a
    w_assignments = comp ? staff_assignments.joins(:gig).where(gigs: { company_id: comp.id }).includes(gig: :client).to_a : staff_assignments.includes(:gig).to_a

    WorkerBalanceService.new(
      worker: self,
      worker_payments: w_payments,
      worker_assignments: w_assignments
    ).past_balance
  end

  def future_pending_balance(scoped_company = nil)
    comp = scoped_company || ::ActsAsTenant.current_tenant || Current.company || company
    w_payments = comp ? comp.employee_payments.approved.where(user_id: id).to_a : employee_payments.approved.to_a
    w_assignments = comp ? staff_assignments.joins(:gig).where(gigs: { company_id: comp.id }).includes(gig: :client).to_a : staff_assignments.includes(:gig).to_a

    WorkerBalanceService.new(
      worker: self,
      worker_payments: w_payments,
      worker_assignments: w_assignments
    ).future_balance
  end

  def worker_balance_metrics(scoped_company = nil)
    comp = scoped_company || ::ActsAsTenant.current_tenant || Current.company || company
    w_payments = comp ? comp.employee_payments.approved.where(user_id: id).to_a : employee_payments.approved.to_a
    w_assignments = comp ? staff_assignments.joins(:gig).where(gigs: { company_id: comp.id }).includes(gig: :client).to_a : staff_assignments.includes(:gig).to_a

    WorkerBalanceService.new(
      worker: self,
      worker_payments: w_payments,
      worker_assignments: w_assignments
    ).to_h
  end

  def worker_payment_items(scoped_company = nil)
    comp = scoped_company || ::ActsAsTenant.current_tenant || Current.company || company
    items = []
    assignments = comp ? staff_assignments.joins(:gig).where(gigs: { company_id: comp.id }).includes(gig: :client) : staff_assignments.includes(gig: :client)
    assigned_gig_ids = assignments.map(&:gig_id)

    ep_scope = comp ? comp.employee_payments.where(user_id: id) : employee_payments

    # Pre-agregación en solo 2 queries SQL para eliminar N+1
    paid_by_gig = ep_scope.approved.where(gig_id: assigned_gig_ids).group(:gig_id).sum(:amount)
    pending_by_gig = ep_scope.pending_approval.where(gig_id: assigned_gig_ids).group(:gig_id).sum(:amount)

    # 1. Shows asignados vía StaffAssignment
    assignments.each do |sa|
       paid = sa.total_paid
       pending_approval = pending_by_gig[sa.gig_id].to_f
       expected = sa.agreed_amount.to_f
       is_future = sa.gig.present? && sa.gig.has_not_occurred?
       items << {
         gig: sa.gig,
         title: sa.gig&.client&.name || "Show del #{sa.gig&.date}",
         date: sa.gig&.date,
         expected_amount: expected,
         paid_amount: paid,
         pending_approval_amount: pending_approval,
         pending_amount: sa.pending_balance,
         is_future: is_future,
         type: :assignment,
         assignment: sa
       }
    end

    # 2. Pagos independientes (sin gig asignado)
    standalone_payments = if assigned_gig_ids.empty?
      ep_scope.includes(:gig)
    else
      ep_scope.includes(:gig).where("gig_id IS NULL OR gig_id NOT IN (?)", assigned_gig_ids)
    end

    standalone_payments.group_by(&:gig_id).each do |_gig_id, payments|
      gig = payments.first.gig
      paid = payments.select(&:approved?).sum { |p| p.amount.to_f }
      pending_approval = payments.select(&:pending_approval?).sum { |p| p.amount.to_f }
      expected = payments.map { |p| p.expected_amount.to_f }.max || paid
      is_future = gig.present? && gig.has_not_occurred?
      items << {
        gig: gig,
        title: gig ? (gig.client&.name || "Show del #{gig.date}") : "Pago Directo",
        date: gig&.date || payments.first.date_paid || payments.first.created_at.to_date,
        expected_amount: expected,
        paid_amount: paid,
        pending_approval_amount: pending_approval,
        pending_amount: expected - paid,
        is_future: is_future,
        type: :payment,
        payments: payments
      }
    end

    items.sort_by { |i| i[:date] || Date.today }.reverse
  end

  def associate_and_claim_gigs
    return unless company_id.present?

    if client_id.blank?
      # 1. Buscar un Client existente por email dentro de la MISMA empresa
      existing_client = Client.where(company_id: company_id).where.not(email: [nil, '']).find_by(email: email) if email.present?

      # 2. Buscar por coincidencia exacta de Nombre (solo si no está ya reclamado por otro usuario registrado)
      if existing_client.nil? && (name.present? || display_name.present?)
        target_name = (name.presence || display_name).downcase.strip
        name_candidates = Client.where(company_id: company_id).where("LOWER(TRIM(name)) = ?", target_name)
        
        # Excluir clientes que ya están vinculados a OTRA cuenta de usuario distinta
        unclaimed = name_candidates.reject do |c|
          User.where(company_id: company_id, client_id: c.id).where.not(id: id).exists?
        end

        # Elegir aquel cuyo correo esté en blanco o coincida con el del usuario
        existing_client = unclaimed.find { |c| c.email.blank? || (email.present? && c.email.downcase == email.downcase) }
      end

      # 3. Buscar a través de cotizaciones (ClientQuote) con el mismo email
      if existing_client.nil? && email.present?
        quote_match = ClientQuote.where(company_id: company_id, client_email: email)
                                 .where.not(client_id: nil)
                                 .first
        if quote_match&.client
          is_claimed = User.where(company_id: company_id, client_id: quote_match.client_id).where.not(id: id).exists?
          existing_client = quote_match.client unless is_claimed
        end
      end

      # 4. Buscar a través de gigs de la misma empresa con el mismo email
      if existing_client.nil? && email.present?
        gig_with_client = Gig.where(company_id: company_id, client_email: email).where.not(client_id: nil).first
        if gig_with_client&.client
          is_claimed = User.where(company_id: company_id, client_id: gig_with_client.client_id).where.not(id: id).exists?
          existing_client = gig_with_client.client unless is_claimed
        end
      end

      if existing_client
        # Vinculamos al cliente existente y actualizamos su email o nombre si estaban vacíos
        updates = {}
        updates[:email] = email if existing_client.email.blank? && email.present?
        updates[:name] = name if existing_client.name.blank? && name.present?
        existing_client.update(updates) if updates.any?
        
        self.update_column(:client_id, existing_client.id) unless client_id == existing_client.id
      else
        # Último recurso: crear un nuevo Client para esta empresa
        new_client = Client.create!(
          email: email,
          name: display_name,
          phone: "0000000000",
          company_id: company_id
        )
        self.update_column(:client_id, new_client.id)
      end
    end

    # 5. Reclamar los Gigs y Presupuestos con este correo dentro de la misma empresa
    claim_gigs
  end

  def claim_gigs
    return unless company_id.present? && client_id.present?
    Gig.where(company_id: company_id, client_email: email).update_all(client_id: client_id)
    ClientQuote.where(company_id: company_id, client_email: email).update_all(client_id: client_id)
  end

  def self.find_or_create_client_user(company:, client:, email: nil, name: nil)
    return nil if company.nil? || client.nil?

    # Buscar usuario existente vinculado a este cliente o a su email
    user = User.where(company_id: company.id, client_id: client.id).first
    user ||= User.where(company_id: company.id, email: client.email).first if client.email.present?

    if user.nil?
      user_email = client.email.presence || email.presence || "cliente_#{client.id}@#{company.slug.presence || 'app'}.com"
      user_name = client.name.presence || name.presence || "Cliente"

      user = User.find_by(email: user_email)
      if user.nil?
        random_pass = SecureRandom.hex(14)
        user = User.new(
          name: user_name,
          email: user_email,
          company: company,
          client: client,
          role: :client,
          password: random_pass,
          password_confirmation: random_pass
        )
        user.save!
      else
        user.update_column(:client_id, client.id) if user.client_id != client.id
      end
    else
      user.update_column(:client_id, client.id) if user.client_id != client.id
    end

    user
  rescue StandardError => e
    Rails.logger.error("Error en User.find_or_create_client_user: #{e.class}: #{e.message}")
    nil
  end

  private

  def assign_default_company
    return if superadmin? || company_id.present?

    # Garantiza aislamiento total: Si un usuario se registra de forma independiente,
    # se le crea su propia empresa única con 30 días de prueba gratuita y se le asigna como Líder.
    user_name = name.presence || email.split('@').first.capitalize
    company_title = company_name_input.presence || "Proyecto de #{user_name}"

    raw_plan = selected_plan_input.to_s.strip
    valid_plan = Company::VALID_PLAN_TIERS.include?(raw_plan) ? raw_plan : 'banda'

    initial_modules = if selected_modules_input.present?
      AppModule.build_modules_hash(selected_modules_input)
    else
      AppModule.build_modules_hash(AppModule.modules_for_package(valid_plan))
    end

    inferred_business_type = Company.business_type_for_plan(valid_plan)

    new_company = Company.create!(
      name: company_title,
      monthly_fee: 0.0,
      status: :active,
      trial_started_at: Time.current,
      trial_ends_at: Company::DEFAULT_TRIAL_DAYS.days.from_now,
      subscription_status: 'trialing',
      plan_tier: valid_plan,
      business_type: inferred_business_type,
      enabled_modules: initial_modules,
      onboarding_completed: false
    )
    self.company_id = new_company.id
    self.role = :leader if role.blank? || client?
  end

  def send_welcome_email
    UserMailer.welcome_email(self).deliver_later
  rescue StandardError => e
    Rails.logger.error "[User#send_welcome_email] #{e.message}"
  end

  def sync_avatar_to_base64
    change = attachment_changes['avatar']
    if change.present?
      attachable = change.attachable
      data = nil
      content_type = nil

      if attachable.is_a?(Hash) && attachable[:io].respond_to?(:read)
        io = attachable[:io]
        data = io.read
        io.rewind if io.respond_to?(:rewind)
        content_type = attachable[:content_type]
      elsif attachable.respond_to?(:read)
        data = attachable.read
        attachable.rewind if attachable.respond_to?(:rewind)
        content_type = attachable.content_type if attachable.respond_to?(:content_type)
      elsif change.blob.present?
        data = (change.blob.download rescue nil)
        content_type = change.blob.content_type
      end

      if data.present?
        self.avatar_base64 = Base64ImageEncoder.encode(data, content_type: content_type, max_dimension: 400, quality: 75)
      end
    elsif avatar_base64.blank? && avatar.attached? && avatar.blob.present?
      data = (avatar.blob.download rescue nil)
      if data.present?
        self.avatar_base64 = Base64ImageEncoder.encode(data, content_type: avatar.blob.content_type, max_dimension: 400, quality: 75)
      end
    end
  end

  def ensure_avatar_base64_persisted
    return if avatar_base64.present? || !avatar.attached? || avatar.blob.nil?

    if blob_exists?(avatar)
      data = (avatar.blob.download rescue nil)
      if data.present?
        encoded_url = Base64ImageEncoder.encode(data, content_type: avatar.blob.content_type, max_dimension: 400, quality: 75)
        update_column(:avatar_base64, encoded_url)
      end
    end
  rescue StandardError => e
    Rails.logger.warn("ensure_avatar_base64_persisted error: #{e.message}")
  end

  def blob_exists?(attachment)
    return false unless attachment&.attached? && attachment.blob
    attachment.blob.service.exist?(attachment.blob.key)
  rescue StandardError
    false
  end
end

