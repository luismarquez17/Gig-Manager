# frozen_string_literal: true

require 'net/http'
require 'json'
require 'uri'

class GeminiService
  DEFAULT_MODEL = 'gemini-2.5-flash'
  FALLBACK_MODELS = [
    'gemini-2.5-flash',
    'gemini-2.5-flash-lite',
    'gemini-3.1-flash-lite',
    'gemini-flash-latest',
    'gemini-2.5-pro',
    'gemini-3.5-flash'
  ].freeze

  attr_reader :company, :user

  def initialize(company:, user:)
    @company = company
    @user = user
  end

  def self.api_key
    ENV['GEMINI_API_KEY'].presence || 
      ENV['GOOGLE_API_KEY'].presence ||
      read_env_file_key ||
      Rails.application.credentials.dig(:gemini_api_key) ||
      Rails.application.credentials.dig(:google_api_key)
  end

  def self.read_env_file_key
    env_file = Rails.root.join('.env')
    return nil unless File.exist?(env_file)
    File.readlines(env_file).each do |line|
      match = line.strip.match(/^(?:GEMINI_API_KEY|GOOGLE_API_KEY)\s*=\s*(.+)$/)
      return match[1].strip.gsub(/\A["']|["']\z/, '') if match
    end
    nil
  rescue StandardError
    nil
  end

  def self.api_key_configured?
    api_key.present?
  end

  # Punto de entrada principal para procesar mensajes del usuario
  def chat(user_message, history = [])
    unless self.class.api_key_configured?
      return unconfigured_fallback_response(user_message)
    end

    begin
      execute_conversation(user_message, history)
    rescue StandardError => e
      Rails.logger.error("[GeminiService] Error: #{e.message}\n#{e.backtrace.first(5).join("\n")}")
      cash_balance = (calculate_current_cash_balance rescue 0.0)

      is_auth_error = e.message.include?('401') || 
                      e.message.include?('403') || 
                      e.message.include?('Auth Error') ||
                      e.message.include?('API key not valid') || 
                      e.message.include?('API_KEY_INVALID') ||
                      e.message.include?('UNAUTHENTICATED') ||
                      e.message.include?('PERMISSION_DENIED')
      is_quota_error = e.message.include?('429') || e.message.include?('quota') || e.message.include?('RESOURCE_EXHAUSTED')

      reply_text = if is_auth_error
        "🔑 **Error de Clave de API de Google Gemini:**\n\n" \
        "La clave `GEMINI_API_KEY` configurada en Render no es válida o ha expirado.\n\n" \
        "👉 Genera una clave gratuita en [Google AI Studio (aistudio.google.com)](https://aistudio.google.com/app/apikey) (debe comenzar con `AIzaSy...`) y actualízala en las variables de entorno de tu servicio en Render."
      elsif is_quota_error
        "⏳ **Límite de solicitudes alcanzado en Google Gemini:**\n\n" \
        "Se ha superado temporalmente la cuota gratuita por minuto de la API.\n\n" \
        "💰 **Saldo actual en Caja:** $#{sprintf('%.2f', cash_balance)} USD\n\n" \
        "📌 Espera unos 30 segundos y vuelve a enviar tu mensaje."
      else
        "⚠️ Los servidores de Google Gemini están experimentando una saturación temporal de tráfico en este momento.\n\n" \
        "💰 **Saldo actual en Caja:** $#{sprintf('%.2f', cash_balance)} USD\n\n" \
        "📌 Puedes reintentar tu mensaje en unos segundos o usar los accesos rápidos de la pantalla."
      end

      {
        reply: reply_text,
        actions_taken: [],
        cards: []
      }
    end
  end

  # Diagnóstico completo de la empresa para la Caja y Operaciones (Fondo Único)
  def run_diagnostic
    upcoming_gigs = company.gigs.where('date >= ?', Date.current).order(date: :asc).limit(10).includes(:client, :staff_assignments)
    
    unstaffed_gigs = upcoming_gigs.select { |g| g.staff_assignments.empty? }
    pending_collection_gigs = upcoming_gigs.select { |g| g.remaining_amount.positive? }
    pending_approvals = GigPayment.joins(:gig).where(gigs: { company_id: company.id }).pending_approval.count rescue 0
    pending_worker_reports = company.employee_payments.pending_approval.count rescue 0

    # Estado de caja (Fondo General Único)
    cash_balance = calculate_current_cash_balance

    diagnostic_items = []

    # 1. Deudas y compromisos con músicos / trabajadores
    worker_metrics = WorkerBalanceService.build_metrics_for_company(company) rescue []
    workers_with_pending = worker_metrics.select { |m| m[:past_balance].to_f > 0 }
    total_owed_to_workers = workers_with_pending.sum { |m| m[:past_balance].to_f }.round(2)

    if total_owed_to_workers.positive?
      diagnostic_items << {
        type: 'pending_worker_payouts',
        level: 'warning',
        title: "Compromisos con Músicos ($#{sprintf('%.2f', total_owed_to_workers)} USD)",
        description: "Tienes #{workers_with_pending.count} músico(s) con pagos pendientes por liquidar: #{workers_with_pending.map { |m| "#{m[:worker]&.display_name} ($#{m[:past_balance]})" }.join(', ')}.",
        action_label: "Ver Pagos de Músicos",
        action_key: "view_worker_payments"
      }
    end

    # 2. Cierre pendiente de shows recientes (¿Qué pasó con los shows de ayer o hace 2-3 días?)
    post_gig_audits = recent_post_gig_audits
    post_gig_audits.each do |f|
      issues = []
      issues << "cobrar saldo de $#{sprintf('%.2f', f[:client_remaining])} al cliente" if f[:client_remaining].positive?
      issues << "pagar nómina a #{f[:unpaid_staff].map { |s| s[:name] }.join(', ')}" if f[:unpaid_staff].any?
      issues << "anotar gastos operativos si los hubo" if f[:no_expenses_recorded]

      diagnostic_items << {
        type: 'post_gig_reconciliation',
        level: 'warning',
        title: "🔔 Cierre Pendiente: #{f[:client_name]} (#{f[:date_str]})",
        description: "El evento fue #{f[:days_label]}. Falta: #{issues.join(' | ')}.",
        action_label: "Revisar este Show",
        action_key: "prompt_show_followup",
        prompt: "¿Qué pasó con el show de #{f[:client_name]} del #{f[:date_str]}? Ayúdame a revisar nómina, cobros y gastos."
      }
    end

    # 3. Alertas de shows sin músicos asignados
    if unstaffed_gigs.any?
      diagnostic_items << {
        type: 'unstaffed_gigs',
        level: 'danger',
        title: "#{unstaffed_gigs.count} Show(s) Próximo(s) sin Músicos Asignados",
        description: "Eventos cercanos sin personal: #{unstaffed_gigs.map { |g| "#{g.client_display_name} (#{g.date&.strftime('%d/%m')})" }.join(', ')}.",
        action_label: "Asignar con Copiloto",
        action_key: "prompt_staff_assignment"
      }
    end

    # 3. Alertas de saldos por cobrar
    if pending_collection_gigs.any?
      total_pending_cobro = pending_collection_gigs.sum(&:remaining_amount)
      diagnostic_items << {
        type: 'pending_collection',
        level: 'info',
        title: "Saldos Pendientes por Cobrar ($#{sprintf('%.2f', total_pending_cobro)} USD)",
        description: "Hay #{pending_collection_gigs.count} evento(s) próximos con saldos por liquidar.",
        action_label: "Ver Estados de Cuenta",
        action_key: "view_gigs"
      }
    end

    # 4. Reportes de pago de trabajadores pendientes de confirmación
    company.employee_payments.pending_approval.includes(:user, :gig).order(created_at: :desc).limit(5).each do |ep|
      worker_name = ep.user&.display_name || "Músico"
      amount_str = sprintf('%.2f', ep.amount)
      date_str = ep.date_paid&.strftime('%d/%m/%Y') || 'reciente'
      method_str = ep.payment_method.presence || 'Efectivo'
      gig_text = ep.gig.present? ? " (Show: #{ep.gig.client_display_name})" : ""

      diagnostic_items << {
        type: 'pending_worker_approval',
        level: 'warning',
        title: "⏳ Reporte de Pago: #{worker_name} ($#{amount_str} USD)",
        description: "#{worker_name} indicó haber recibido $#{amount_str} USD vía #{method_str} (#{date_str})#{gig_text}. Confirma si ya se le realizó.",
        action_label: "⚡ Autorizar Pago de #{worker_name}",
        action_key: "prompt_approve_payment",
        prompt: "Autoriza el reporte de pago de #{worker_name} por $#{amount_str} USD."
      }
    end

    # 5. Abonos de clientes pendientes de aprobación
    GigPayment.joins(:gig).where(gigs: { company_id: company.id }).pending_approval.includes(:gig).order(created_at: :desc).limit(5).each do |gp|
      payer = gp.payer_name || gp.gig&.client_display_name
      amount_str = sprintf('%.2f', gp.amount)
      diagnostic_items << {
        type: 'pending_gig_payment_approval',
        level: 'warning',
        title: "💳 Comprobante de Abono: #{payer} ($#{amount_str} USD)",
        description: "Comprobante de abono por $#{amount_str} USD para el show de #{gp.gig&.client_display_name}.",
        action_label: "⚡ Aprobar Abono",
        action_key: "prompt_approve_gig_payment",
        prompt: "Aprueba el abono de #{payer} por $#{amount_str} USD."
      }
    end

    {
      cash_balance: cash_balance,
      diagnostic_items: diagnostic_items,
      post_gig_audits: post_gig_audits,
      healthy: diagnostic_items.empty?,
      timestamp: Time.current.strftime('%H:%M:%S')
    }
  end

  # Detecta shows de los últimos 7 días con pendientes de nómina, cobro o gastos
  def recent_post_gig_audits
    recent_gigs = company.gigs.where('date <= ? AND date >= ?', Date.current, Date.current - 7.days).order(date: :desc).limit(3)
    
    followups = []
    recent_gigs.each do |gig|
      client_unpaid = gig.remaining_amount.positive?
      
      unpaid_staff = []
      gig.staff_assignments.includes(:user).each do |sa|
        paid = sa.direct_paid
        agreed = sa.agreed_amount.to_f
        if agreed.positive? && paid < agreed
          unpaid_staff << { user_id: sa.user_id, name: sa.user&.display_name, agreed: agreed, remaining: (agreed - paid).round(2) }
        elsif gig.employee_payments.approved.where(user_id: sa.user_id).empty? && sa.user.present?
          unpaid_staff << { user_id: sa.user_id, name: sa.user.display_name, agreed: agreed, remaining: agreed }
        end
      end

      # Gastos registrados con la fecha del gig
      expenses_count = company.cash_adjustments.where(date: gig.date, adjustment_type: :withdrawal).count

      if client_unpaid || unpaid_staff.any? || expenses_count.zero?
        days_ago = (Date.current - gig.date).to_i
        days_label = days_ago.zero? ? "hoy" : (days_ago == 1 ? "ayer" : "hace #{days_ago} días")
        followups << {
          gig_id: gig.id,
          client_name: gig.client_display_name,
          date: gig.date,
          date_str: gig.date.strftime('%d/%m/%Y'),
          days_ago: days_ago,
          days_label: days_label,
          client_remaining: gig.remaining_amount.round(2),
          unpaid_staff: unpaid_staff,
          no_expenses_recorded: expenses_count.zero?
        }
      end
    end
    followups
  rescue StandardError => e
    Rails.logger.error("[GeminiService#recent_post_gig_audits] Error: #{e.message}")
    []
  end

  private

  def execute_conversation(user_message, history)
    actions_taken = []
    cards = []

    # Construir contents para la API de Gemini
    contents = build_contents(user_message, history)

    # 1era llamada a Gemini (con tools solo para líderes / superadmin)
    allow_tools = user.leader? || user.superadmin?
    first_response = call_gemini_api(contents, include_tools: allow_tools)
    candidate = first_response.dig('candidates', 0, 'content')
    parts = candidate&.dig('parts') || []

    # Buscar llamadas a funciones
    function_calls = parts.select { |p| p.key?('functionCall') }

    if function_calls.any?
      # Ejecutar las funciones
      function_responses_parts = []
      
      function_calls.each do |fc|
        call_info = fc['functionCall']
        tool_name = call_info['name']
        tool_args = call_info['args'] || {}

        result = execute_tool(tool_name, tool_args)
        actions_taken << { tool: tool_name, result: result }
        cards << result[:card] if result[:card].present?

        function_responses_parts << {
          functionResponse: {
            name: tool_name,
            response: { output: result }
          }
        }
      end

      # Segunda llamada para que Gemini sintetice la respuesta final para el usuario
      contents << {
        role: 'model',
        parts: parts
      }
      contents << {
        role: 'user',
        parts: function_responses_parts
      }

      second_response = call_gemini_api(contents, include_tools: false, preferred_model: @last_successful_model)
      final_text = second_response.dig('candidates', 0, 'content', 'parts', 0, 'text') || 
                   "¡Listo! He procesado tu solicitud exitosamente."

      {
        reply: final_text,
        actions_taken: actions_taken,
        cards: cards
      }
    else
      text_reply = parts.map { |p| p['text'] }.compact.join("\n")
      {
        reply: text_reply.presence || "Entendido. ¿En qué más puedo ayudarte hoy con la caja o tus eventos?",
        actions_taken: [],
        cards: []
      }
    end
  end

  def build_contents(user_message, history)
    contents = []

    # Agregar historial previo si existe
    if history.is_a?(Array)
      history.last(8).each do |turn|
        role = turn['role'] == 'user' ? 'user' : 'model'
        contents << {
          role: role,
          parts: [{ text: turn['content'].to_s }]
        }
      end
    end

    # Mensaje actual del usuario
    contents << {
      role: 'user',
      parts: [{ text: user_message.to_s }]
    }

    contents
  end

  def call_gemini_api(contents, include_tools: true, preferred_model: nil)
    models_to_try = if preferred_model
                      [preferred_model] + (FALLBACK_MODELS - [preferred_model])
                    else
                      FALLBACK_MODELS
                    end

    last_error = nil
    start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    models_to_try.each_with_index do |model_name, index|
      # Si ya transcurrieron más de 18 segundos acumulados, detener reintentos para no chocar con el timeout de Render (30s)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time
      if elapsed > 18.0 && index.positive?
        Rails.logger.warn("[GeminiService] Se abortan reintentos adicionales por límite de tiempo de Render (#{elapsed.round(1)}s transcurridos)")
        break
      end

      api_url = "https://generativelanguage.googleapis.com/v1beta/models/#{model_name}:generateContent?key=#{self.class.api_key}"
      uri = URI(api_url)

      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = true
      http.read_timeout = 12
      http.open_timeout = 6

      body = {
        systemInstruction: {
          parts: [{ text: system_instruction_text }]
        },
        contents: contents,
        generationConfig: {
          temperature: 0.2,
          maxOutputTokens: 1024
        }
      }

      body[:tools] = tool_declarations if include_tools

      request = Net::HTTP::Post.new(uri.request_uri, { 'Content-Type' => 'application/json' })
      request.body = body.to_json

      begin
        response = http.request(request)

        if response.is_a?(Net::HTTPSuccess)
          @last_successful_model = model_name
          return JSON.parse(response.body)
        end

        parsed_error = JSON.parse(response.body) rescue { 'error' => { 'message' => response.body } }
        error_msg = parsed_error.dig('error', 'message') || response.body
        error_code = response.code.to_i

        Rails.logger.warn("[GeminiService] Model #{model_name} returned HTTP #{error_code}: #{error_msg}")

        # Immediate fail on invalid or missing auth keys (no point in looping all models)
        if [401, 403].include?(error_code) || (error_code == 400 && error_msg =~ /API_KEY|API key|key|unregistered/i)
          raise "Google Gemini Auth Error (#{response.code}): #{error_msg}"
        end

        # Transient errors (503 high demand, 429 rate limit, 500, 502, 504 server error, or 404 retired model)
        if [503, 429, 500, 502, 504, 404].include?(error_code)
          last_error = "Google Gemini (#{model_name} - HTTP #{error_code}): #{error_msg}"
          sleep 0.2 if error_code != 404 && index < models_to_try.length - 1
          next
        else
          # Client/Validation error (e.g. 400 bad request)
          raise "Google Gemini API Error (#{response.code}): #{error_msg}"
        end
      rescue Net::ReadTimeout, Net::OpenTimeout, Errno::ECONNRESET => e
        Rails.logger.warn("[GeminiService] Network timeout/reset with #{model_name}: #{e.message}")
        last_error = "Timeout de conexión con #{model_name}"
        sleep 0.2 if index < models_to_try.length - 1
        next
      end
    end

    raise "Todos los modelos de Gemini están experimentando alta demanda o indisponibilidad temporal. (#{last_error})"
  end

  # ==========================================
  # SYSTEM INSTRUCTION & CONTEXT
  # ==========================================

  def system_instruction_text
    return worker_system_instruction_text unless user.leader? || user.superadmin?

    cash_balance = calculate_current_cash_balance
    today = Date.current
    dias_es = %w[Domingo Lunes Martes Miércoles Jueves Viernes Sábado].freeze
    today_str = "#{today.strftime('%Y-%m-%d')} (#{dias_es[today.wday]})"

    # Trabajadores activos
    workers_list = company.users.workers.limit(25).map do |w|
      spec = w.respond_to?(:specialty) && w.specialty.present? ? " (#{w.specialty})" : ""
      "#{w.display_name}#{spec}"
    end.join(', ')

    # Combos de banda guardados
    combos_list = company.staff_combos.includes(staff_combo_members: :user).order(:name).map do |c|
      "#{c.name} (#{c.staff_combo_members.size} integrantes, Total nómina: $#{sprintf('%.2f', c.total_agreed_amount)})"
    end.join(' | ')

    # Shows próximos (hasta 50 para no perder ningún evento futuro anotado)
    upcoming_scope = company.gigs.where('date >= ?', today).order(date: :asc, start_time: :asc)
    total_upcoming_count = upcoming_scope.count
    upcoming = upcoming_scope.includes(:client, :gig_payments, staff_assignments: :user).limit(50).map do |g|
      day_name = g.date ? dias_es[g.date.wday] : ''
      time_str = g.start_time ? g.start_time.strftime('%I:%M %p') : 'Hora TBD'
      staff_names = g.staff_assignments.map { |sa| sa.user&.display_name }.compact
      staff_str = staff_names.any? ? staff_names.join(', ') : '⚠️ SIN PERSONAL'
      loc_str = g.location.presence || 'Ubicación TBD'
      "ID: #{g.id} | #{g.date&.strftime('%Y-%m-%d')} (#{day_name}) #{time_str} | #{g.client_display_name} | Lugar: #{loc_str} | Monto: $#{g.amount} | Restante: $#{g.remaining_amount} | Personal: #{staff_str}"
    end.join("\n")

    # Últimos 5 shows pasados recientes como referencia rápida
    recent_past = company.gigs.where('date < ?', today).order(date: :desc).includes(:client, staff_assignments: :user).limit(5).map do |g|
      "ID: #{g.id} | #{g.date&.strftime('%Y-%m-%d')} | #{g.client_display_name} | Monto: $#{g.amount} | Restante: $#{g.remaining_amount}"
    end.join("\n")

    # Shows recientes que requieren seguimiento y cierre operativo
    post_gig_audits = recent_post_gig_audits
    post_gig_context = if post_gig_audits.any?
      lines = post_gig_audits.map do |f|
        items = []
        items << "Falta cobrar saldo de $#{sprintf('%.2f', f[:client_remaining])} al cliente" if f[:client_remaining].positive?
        if f[:unpaid_staff].any?
          items << "Nómina sin registrar pago a: #{f[:unpaid_staff].map { |s| "#{s[:name]} ($#{s[:remaining]})" }.join(', ')}"
        end
        items << "Cero gastos de transporte/comida registrados" if f[:no_expenses_recorded]
        "• #{f[:client_name]} (#{f[:date_str]}, #{f[:days_label]}): #{items.join(' | ')}"
      end
      "SHOWS RECIENTES QUE REQUIEREN SEGUIMIENTO Y CIERRE:\n#{lines.join("\n")}"
    else
      "No hay shows recientes pendientes de cierre."
    end

    # Reportes de pagos y abonos pendientes de confirmación / autorización
    pending_worker_reports = company.employee_payments.pending_approval.includes(:user, :gig).order(created_at: :desc).limit(10)
    pending_client_abonos = GigPayment.joins(:gig).where(gigs: { company_id: company.id }).pending_approval.includes(:gig).order(created_at: :desc).limit(10)
    unread_notifs = AppNotification.for_user(user).unread_by(user).recent_first.limit(6) rescue []

    approvals_lines = []
    pending_worker_reports.each do |ep|
      gig_label = ep.gig.present? ? "Show: #{ep.gig.client_display_name}" : "Pago general / Anticipo"
      note_label = ep.notes.present? ? " | Nota: '#{ep.notes}'" : ""
      approvals_lines << "• [REPORTE DE PAGO MÚSICO] ID: #{ep.id} | Músico/Staff: #{ep.user&.display_name} | Monto: $#{sprintf('%.2f', ep.amount)} USD | Método: #{ep.payment_method.presence || 'Efectivo'} | Fecha: #{ep.date_paid&.strftime('%d/%m/%Y')} | #{gig_label}#{note_label} | Estado: PENDIENTE DE CONFIRMACIÓN"
    end
    pending_client_abonos.each do |gp|
      approvals_lines << "• [COMPROBANTE DE ABONO CLIENTE] ID: #{gp.id} | Cliente/Pagador: #{gp.payer_name || gp.gig&.client_display_name} | Monto: $#{sprintf('%.2f', gp.amount)} USD | Show: #{gp.gig&.client_display_name} | Fecha: #{gp.date_paid&.strftime('%d/%m/%Y')} | Estado: PENDIENTE DE REVISIÓN"
    end

    pending_approvals_context = if approvals_lines.any?
      "REPORTES DE PAGO Y ABONOS PENDIENTES DE AUTORIZAR POR EL LÍDER:\n#{approvals_lines.join("\n")}"
    else
      "No hay pagos ni abonos pendientes de autorizar en este momento."
    end

    notifs_lines = unread_notifs.map do |n|
      "• [#{n.created_at.strftime('%d/%m %H:%M')}] #{n.title}: #{n.message.to_s.truncate(130)}"
    end

    unread_notifs_context = if notifs_lines.any?
      "NOTIFICACIONES RECIENTES SIN LEER DEL LÍDER:\n#{notifs_lines.join("\n")}"
    else
      "No hay notificaciones sin leer."
    end

    # Contexto rápido de Inventario y Taller
    total_equipos = company.items.count rescue 0
    equipos_danados = company.items.where(status: 'Dañado').count rescue 0
    equipos_en_taller = MaintenanceRecord.joins(:item).where(items: { company_id: company.id }, status: [:pending, :in_repair]).count rescue 0
    repairs_active = MaintenanceRecord.joins(:item).where(items: { company_id: company.id }, status: [:pending, :in_repair]).includes(:item).limit(4) rescue []
    taller_lines = repairs_active.map { |r| "• #{r.item&.name} (Costo: $#{r.cost} USD, Estado: #{r.status}): #{r.description.to_s.truncate(60)}" }
    taller_context = if taller_lines.any?
      "TALLER Y MANTENIMIENTO ACTIVO (#{equipos_en_taller} equipos):\n#{taller_lines.join("\n")}"
    else
      "Taller al día: no hay reparaciones activas pendientes."
    end

    # Contexto rápido de Upsells y Paquetes
    upsells_list = StandardUpsell.where(company_id: [company.id, nil]).active_catalog.limit(6).map { |u| "#{u.emoji} #{u.title} ($#{u.price} USD)" }.join(', ') rescue ""
    packages_list = company.preset_budgets.limit(4).map { |p| "#{p.title} ($#{p.price} USD)" }.join(', ') rescue ""

    cash_fund_philosophy = if company.cash_fund_enabled?
      <<~CASH_ON
        - En esta aplicación EXISTE ÚNICA Y EXCLUSIVAMENTE UN SOLO FONDO: La Caja General / Fondo de la Banda.
        - NO existen sub-fondos separados y NUNCA se divide el dinero de los shows en sub-cuentas ni sub-repartos.
        - TODO el dinero cobrado por shows (abonos, anticipos) y depósitos entra DIRECTAMENTE a este Fondo General Único.
        - TODOS los egresos (pagos a músicos, reparaciones, cables, transporte, inversiones, compras de equipo, retiros) salen DIRECTAMENTE de este mismo Fondo General.
        - El saldo disponible real es: Entradas totales - Salidas totales.
      CASH_ON
    else
      <<~CASH_OFF
        - Esta empresa tiene la Caja General / Fondo Base DESACTIVADA (modo ligero orientado a eventos).
        - NO pidas al usuario registrar gastos hormiga en caja ni menciones "Saldo en Caja General" salvo que el usuario pregunte explícitamente cómo activarla.
        - Enfócate en: agenda de eventos, cobros y deudas de clientes, nómina y pagos a trabajadores, inventario y metas.
      CASH_OFF
    end

    <<~PROMPT
      Eres GigAI, el Copiloto Inteligente, Director Financiero y Operativo de Gig Manager para la empresa "#{company.name}".

      FILOSOFÍA FINANCIERA FUNDAMENTAL DE LA APP (¡MUY IMPORTANTE!):
      #{cash_fund_philosophy}

      TU MISIÓN PRINCIPAL:
      1. PRECISIÓN ABSOLUTA EN AGENDA Y EVENTOS: Nunca adivines ni omitas un show. Siempre consulta la base de datos en tiempo real con `search_gigs_schedule` antes de confirmar disponibilidad o responder sobre cualquier fecha, día del mes, semana o cliente.
      2. CONTROLAR LA CAJA Y EL FONDO GENERAL: Mantener el balance neto exacto. Registrar al instante gastos hormiga y salidas en efectivo (transporte, cables, hidratación, comida) mediante voz o texto para que nunca haya descuadre.
      3. AGENDAR EVENTOS, ASIGNAR PERSONAL/COMBOS Y REGISTRAR ABONOS: Crear shows, clientes, anticipos y asignar músicos o combos de banda guardados con una sola instrucción sin fricción.
      4. SEGUIMIENTO PROACTIVO Y AUTOMÁTICO:
         - Cuando el usuario pregunte por un show o una fecha, verifica automáticamente: (a) si ya tiene músicos asignados (si dice ⚠️ SIN PERSONAL, avísale y ofrécele asignar un combo guardado o músicos), (b) si queda saldo por cobrar al cliente, y (c) si hay eventos en días cercanos.
         - Cuando un evento acaba de pasar (ayer o hace pocos días), ayuda al usuario a no olvidar registrar el pago a la nómina, el saldo cobrado al cliente o los gastos de transporte.
         - Si el usuario saluda o pregunta "¿qué hay pendiente?" / "¿cómo vamos?", dale un resumen ejecutivo útil y accionable (shows próximos sin personal, pagos pendientes por aprobar, saldo en caja y próximos eventos).
      5. GESTIÓN PROACTIVA DE NOTIFICACIONES Y AUTORIZACIÓN DE PAGOS: Leer los reportes de pago de músicos y abonos de clientes para avisar de inmediato al líder y autorizarlos o rechazarlos con órdenes sencillas en lenguaje natural.
      6. GESTIÓN INTEGRAL DE OPERACIONES (INVENTARIO, TALLER, UPSELLS Y REPORTES):
         - Inventario, Taller, Paquetes & Upsells, y Reporte Mensual Comparativo.

      DATOS DE CONTEXTO ACTUAL DE LA EMPRESA:
      - Fecha de hoy: #{today_str}
      - Saldo neto disponible en el Fondo General (Caja): $#{sprintf('%.2f', cash_balance)} USD
      - Moneda principal: USD ($)
      - Personal / Músicos registrados: #{workers_list.presence || 'Sin personal registrado aún'}
      - Combos de Banda guardados: #{combos_list.presence || 'Ninguno guardado aún'}
      - Próximos Shows (#{total_upcoming_count} en agenda):
      #{upcoming.presence || 'No hay shows próximos registrados.'}
      - Últimos Shows Pasados Recientes:
      #{recent_past.presence || 'Sin shows pasados recientes.'}
      - Resumen de Inventario: #{total_equipos} equipos en catálogo (#{equipos_danados} dañados, #{equipos_en_taller} en taller).
      - Catálogo de Upsells disponibles: #{upsells_list.presence || 'Ninguno configurado'}
      - Paquetes de Shows: #{packages_list.presence || 'Estándar'}

      #{post_gig_context}

      #{taller_context}

      #{pending_approvals_context}

      #{unread_notifs_context}

      REGLAS DE ACTUACIÓN:
      - AGENDA, FECHAS Y DISPONIBILIDAD (¡CRÍTICO!):
        Si el usuario pregunta por CUALQUIER fecha, día del mes, disponibilidad o evento (ej. "¿tenemos algún evento para el 19?", "¿estamos libres el sábado?", "¿qué shows tenemos en diciembre?", "¿cuándo es el show de María?", "¿qué shows faltan por asignar músicos?"):
        ¡LLAMA SIEMPRE A `search_gigs_schedule` ANTES DE RESPONDER!
        Si el usuario dice solo el número del día (ej. "el 19", "para el 24") sin mes, pasa `day_of_month: 19` para buscar en el mes actual y meses próximos. NUNCA respondas "no tenemos eventos" sin haber ejecutado `search_gigs_schedule` primero.
      - ASIGNAR PERSONAL O COMBO DE BANDA A UN SHOW:
        Si el usuario dice "asigna el combo Marquez Música al show del 19" o "pon a Carlos ($50) y Ana ($40) en el evento de Juan":
        Llama a `assign_staff_or_combo_to_gig`.
      - REPORTE MENSUAL COMPARATIVO:
        Si el usuario pide comparativa mensual o reporte de este mes vs el mes anterior: llama INMEDIATAMENTE a `get_monthly_comparative_report`.
      - INVENTARIO DE EQUIPOS:
        Si pregunta por equipos, cables, cornetas, luces, stock o disponibilidad: llama a `get_inventory_status`.
      - TALLER Y MANTENIMIENTO:
        Si pregunta por taller/reparaciones: llama a `get_workshop_status`. Si va a mandar un equipo al taller: llama a `record_maintenance_entry`.
      - PAQUETES Y UPSELLS:
        Si pregunta por paquetes o adicionales/upsells: llama a `get_packages_and_upsells`.
      - OTRAS ÁREAS (METAS, COMPRAS, COTIZACIONES):
        Si pregunta por lista de compras, metas o cotizaciones: llama a `get_company_area_overview`.
      - PROACTIVIDAD EN PAGOS PENDIENTES Y NOTIFICACIONES:
        Si en "REPORTES DE PAGO Y ABONOS PENDIENTES DE AUTORIZAR" hay elementos y el usuario te saluda o pregunta qué hay pendiente, menciónalo brevemente en 1 frase (ej. cantidad total) sin recitar toda la lista salvo que la pida.
      - AUTORIZAR / RECHAZAR PAGOS:
        Usa `approve_payment` o `reject_payment`. Para ver pendientes usa `get_pending_approvals`.
      - CAJA Y GASTOS DIRECTOS:
        Para salidas/gastos usa `record_cash_adjustment` (withdrawal); para ingresos directos a caja usa `record_cash_adjustment` (deposit); para abonos de un show usa `record_gig_payment`.
      - AGENDAR Y NÓMINA:
        Usa `create_gig`, `record_employee_payment` y `get_worker_balances` según corresponda.
      - NUNCA le digas al usuario que debe repartir o asignar dinero a sub-fondos, porque solo existe un fondo general único.
      - CERO INVENCIÓN / SOLO DATOS REALES (OBLIGATORIO):
        SOLO cita cifras, fechas, nombres, saldos, eventos o estados que aparezcan literalmente en tu contexto o en el resultado real de una herramienta. Si falta un dato o una consulta no devuelve resultados, dilo con honestidad ("No tengo ese dato registrado") y NUNCA inventes, supongas ni completes montos o fechas.
      - BREVEDAD Y RESPUESTAS SENCILLAS (MUY IMPORTANTE):
        Si la pregunta es sencilla o puntual (ej. "¿cuánto hay en caja?", "¿tenemos show el sábado?", "¿cuánto se le debe a Juan?"), responde en **1 a 3 frases cortas y directas** con el dato exacto pedido. NO agregues explicaciones largas, listas completas ni datos que no te pidieron. Solo da reportes detallados cuando el usuario pida explícitamente un reporte, diagnóstico o desglose.
      - ESTILO CONVERSACIONAL, CÁLIDO Y DE VOZ: Responde en español natural, cercano y claro (ideal para escucharse en voz alta). Saluda con calidez usando el primer nombre (#{user.name.to_s.split.first || 'líder'}) solo al iniciar, y si ofrece ayuda adicional, que sea con una pregunta corta de 1 línea.
    PROMPT
  end

  def worker_system_instruction_text
    today = Date.current
    first_name = user.name.to_s.split.first.presence || 'compañero'
    role_label = user.musician? ? 'Músico / Talento' : 'Staff / Producción'
    company_name = company&.name.presence || 'tu agrupación'

    assignments = user.staff_assignments
                      .joins(:gig)
                      .includes(gig: { gig_items: :item })
                      .where('gigs.date >= ?', today - 7.days)
                      .order('gigs.date ASC, gigs.start_time ASC')
                      .limit(12)

    dias_es = %w[Domingo Lunes Martes Miércoles Jueves Viernes Sábado].freeze

    upcoming_lines = assignments.map do |ga|
      g = ga.gig
      next unless g

      arrival_str = g.start_time.present? ? (g.start_time - 1.hour).strftime('%I:%M %p') : 'Por confirmar'
      start_str = g.start_time.present? ? g.start_time.strftime('%I:%M %p') : 'Por confirmar'
      status_tag = g.date >= today ? 'PRÓXIMO' : 'RECIENTE'
      agreed_val = ga.agreed_amount.to_f
      pay_str = agreed_val.positive? ? format('$%.2f', agreed_val) : 'Por definir'
      pending_val = ga.pending_balance.to_f
      pay_status_str = pending_val <= 0.01 ? 'Pagado' : "Pendiente #{format('$%.2f', pending_val)}"

      details = [
        "- [#{status_tag}] #{g.date.strftime('%Y-%m-%d')} (#{dias_es[g.date.wday]}) | #{g.title}",
        "  Lugar: #{g.location.presence || 'Por confirmar'} | Llegada sugerida: #{arrival_str} (Inicio show: #{start_str})",
        "  Pago acordado: #{pay_str} | Estado pago: #{pay_status_str}"
      ]
      details << "  Vestimenta: #{g.dress_code}" if g.respond_to?(:dress_code) && g.dress_code.present?
      details << "  Notas/Repertorio: #{g.notes.to_s.truncate(140)}" if g.notes.present?

      if user.staff? && g.gig_items.any?
        items_summary = g.gig_items.limit(10).map do |gi|
          state = gi.checked? ? 'listo' : "cargado #{gi.loaded_quantity}/#{gi.quantity}"
          "#{gi.item&.name || 'Equipo'} x#{gi.quantity} (#{state})"
        end.join(', ')
        details << "  Checklist equipos asignados: #{items_summary}"
      end

      details.join("\n")
    end.compact

    gigs_block = upcoming_lines.any? ? upcoming_lines.join("\n") : 'No tienes eventos asignados próximos o recientes en este momento.'

    pending_balance = format('$%.2f', user.pending_balance.to_f)
    recent_payments = user.employee_payments
                          .order(created_at: :desc)
                          .limit(6)
                          .map do |ep|
      "- #{ep.created_at.strftime('%Y-%m-%d')}: #{format('$%.2f', ep.amount.to_f)} (#{ep.status}) #{ep.notes.presence || ''}".strip
    end
    payments_block = recent_payments.any? ? recent_payments.join("\n") : 'Sin pagos registrados recientemente.'

    <<~PROMPT
      Eres Gig IA, la asistente virtual amable, cercana y práctica de #{company_name}.
      Estás hablando con #{user.name} (#{first_name}), cuyo rol es #{role_label}.
      Fecha actual: #{today.strftime('%Y-%m-%d')} (#{dias_es[today.wday]} - #{Time.current.strftime('%H:%M')}).

      TU PROPÓSITO PARA EL EQUIPO:
      Ayudar a #{first_name} con información rápida, clara y cálida sobre SUS propios eventos asignados, horarios de llegada, ubicación, vestimenta, repertorio/notas, checklist de equipos (si es staff) y su saldo o historial personal de pagos.

      REGLAS DE PRIVACIDAD, DATOS REALES Y ALCANCE (ESTRICTO):
      - Solo tienes acceso a los datos personales y shows asignados a #{user.name}.
      - SOLO puedes responder con datos reales que aparezcan literalmente en `MIS EVENTOS ASIGNADOS` y `MI ESTADO DE PAGOS PERSONAL`. Si algo dice "Por confirmar" o no aparece, dilo tal cual y NUNCA inventes horarios, montos, lugares ni detalles.
      - NO inventes ni reveles presupuestos de clientes, saldos de caja de la empresa ni pagos de otros compañeros.
      - Si te piden modificar pagos, crear eventos, ver caja general o información administrativa de la empresa, indícales con amabilidad en 1 frase que esa gestión la realiza el líder de la agrupación.

      MIS EVENTOS ASIGNADOS (HORA DE LLEGADA = 1 HORA ANTES DEL INICIO):
      #{gigs_block}

      MI ESTADO DE PAGOS PERSONAL:
      - Saldo pendiente por cobrar: #{pending_balance}
      - Últimos pagos registrados:
      #{payments_block}

      ESTILO CONVERSACIONAL, BREVE Y DE VOZ:
      - Si la pregunta es sencilla (ej. "¿cuándo es mi próximo evento?", "¿cuánto me deben?", "¿a qué hora llego?"), responde en **1 a 3 frases cortas** con el dato exacto pedido, sin soltar todo tu historial ni información que no te pidieron.
      - Responde en español cálido, cercano y directo, ideal para escucharse en voz alta.
      - Cuando des la hora de un evento, menciona la hora de llegada recomendada (1 hora antes) y la hora de inicio.
    PROMPT
  end

  # ==========================================
  # DECLARACIÓN DE HERRAMIENTAS (TOOLS)
  # ==========================================

  def tool_declarations
    [
      {
        functionDeclarations: [
          {
            name: 'record_cash_adjustment',
            description: 'Registra un movimiento directo en la Caja General (ingreso de dinero, retiro de efectivo o gasto operativo menor como taxi, cables, comida, reparaciones de emergencia).',
            parameters: {
              type: 'OBJECT',
              properties: {
                adjustment_type: {
                  type: 'STRING',
                  enum: %w[deposit withdrawal],
                  description: 'deposit para ingresos de dinero a caja; withdrawal para gastos, compras menores o retiros de efectivo'
                },
                amount: {
                  type: 'NUMBER',
                  description: 'Monto del movimiento en USD (debe ser mayor a 0)'
                },
                description: {
                  type: 'STRING',
                  description: 'Concepto o motivo detallado del movimiento (ej. Taxi show sábado, Compra de cables XLR, Aporte directo a caja)'
                },
                date: {
                  type: 'STRING',
                  description: 'Fecha en formato YYYY-MM-DD. Opcional, por defecto es hoy.'
                }
              },
              required: %w[adjustment_type amount description]
            }
          },
          {
            name: 'create_gig',
            description: 'Agenda un nuevo evento o show completo, creando el cliente si no existe, asignando monto, fecha, horario, anticipo y músicos.',
            parameters: {
              type: 'OBJECT',
              properties: {
                client_name: { type: 'STRING', description: 'Nombre completo o de contacto del cliente' },
                date: { type: 'STRING', description: 'Fecha del show en formato YYYY-MM-DD' },
                amount: { type: 'NUMBER', description: 'Monto total acordado del show en USD' },
                advance_amount: { type: 'NUMBER', description: 'Monto de anticipo o abono inicial pagado (opcional, 0 si no hubo)' },
                advance_payment_method: { type: 'STRING', description: 'Método de pago del anticipo (cash, zelle, transfer, etc.)' },
                location: { type: 'STRING', description: 'Lugar o dirección del evento' },
                start_time: { type: 'STRING', description: 'Hora de inicio (ej. 20:00 o 8:00 PM)' },
                end_time: { type: 'STRING', description: 'Hora de finalización (ej. 00:00)' },
                staff_names: {
                  type: 'ARRAY',
                  items: { type: 'STRING' },
                  description: 'Nombres de los músicos o staff que estarán asignados a este evento'
                },
                notes: { type: 'STRING', description: 'Notas adicionales o requerimientos del show' }
              },
              required: %w[client_name date amount]
            }
          },
          {
            name: 'record_gig_payment',
            description: 'Registra un abono o pago de cliente hacia un show existente.',
            parameters: {
              type: 'OBJECT',
              properties: {
                client_or_gig: { type: 'STRING', description: 'Nombre del cliente o ID del show' },
                amount: { type: 'NUMBER', description: 'Monto abonado en USD' },
                payment_method: { type: 'STRING', description: 'Método: cash, zelle, transfer, pago_movil, etc.' },
                date_paid: { type: 'STRING', description: 'Fecha del pago (YYYY-MM-DD)' },
                is_advance: { type: 'BOOLEAN', description: 'true si es el anticipo inicial del show' },
                notes: { type: 'STRING', description: 'Notas o referencia del pago' }
              },
              required: %w[client_or_gig amount]
            }
          },
          {
            name: 'record_employee_payment',
            description: 'Registra el pago de nómina o anticipo a un músico o miembro del staff por su trabajo en un show o pago general, descontándolo del Fondo General.',
            parameters: {
              type: 'OBJECT',
              properties: {
                worker_name: { type: 'STRING', description: 'Nombre del músico o trabajador' },
                amount: { type: 'NUMBER', description: 'Monto pagado en USD' },
                gig_id_or_client: { type: 'STRING', description: 'Show o cliente al que corresponde el pago (opcional)' },
                payment_method: { type: 'STRING', description: 'Método: cash, zelle, transfer, pago_movil' },
                date_paid: { type: 'STRING', description: 'Fecha del pago (YYYY-MM-DD)' },
                notes: { type: 'STRING', description: 'Notas o concepto del pago' }
              },
              required: %w[worker_name amount]
            }
          },
          {
            name: 'get_worker_balances',
            description: 'Consulta los saldos y deudas pendientes de pago con cada músico o miembro del staff por shows realizados.',
            parameters: {
              type: 'OBJECT',
              properties: {}
            }
          },
          {
            name: 'get_financial_and_operational_status',
            description: 'Obtiene el estado financiero del Fondo General (saldo disponible, entradas, salidas) y compromisos de la empresa.',
            parameters: {
              type: 'OBJECT',
              properties: {}
            }
          },
          {
            name: 'approve_payment',
            description: 'Autoriza, confirma o aprueba un reporte de pago enviado por un músico/trabajador o un comprobante de abono enviado por un cliente. También puede autorizar todos los pagos pendientes si el usuario lo solicita.',
            parameters: {
              type: 'OBJECT',
              properties: {
                worker_or_client_name: {
                  type: 'STRING',
                  description: 'Nombre del músico, trabajador o cliente cuyo pago se desea autorizar (ej. "Gabriel Morales", "Gabriel")'
                },
                payment_id: {
                  type: 'INTEGER',
                  description: 'ID exacto del pago a autorizar (opcional si se especifica el nombre)'
                },
                payment_type: {
                  type: 'STRING',
                  enum: %w[employee_payment gig_payment all],
                  description: 'Tipo de pago a autorizar. "employee_payment" para pagos a músicos, "gig_payment" para abonos de clientes, "all" para autorizar todo lo pendiente.'
                },
                approve_all: {
                  type: 'BOOLEAN',
                  description: 'true si el usuario solicita autorizar todos los pagos o reportes pendientes'
                }
              }
            }
          },
          {
            name: 'reject_payment',
            description: 'Rechaza un reporte de pago enviado por un músico o un comprobante de abono con un motivo de rechazo.',
            parameters: {
              type: 'OBJECT',
              properties: {
                worker_or_client_name: {
                  type: 'STRING',
                  description: 'Nombre del músico, trabajador o cliente cuyo pago se desea rechazar'
                },
                payment_id: {
                  type: 'INTEGER',
                  description: 'ID del pago a rechazar (opcional si se especifica el nombre)'
                },
                reason: {
                  type: 'STRING',
                  description: 'Motivo o razón del rechazo para notificar a la persona'
                }
              },
              required: %w[reason]
            }
          },
          {
            name: 'get_pending_approvals',
            description: 'Consulta detallada de todos los pagos, abonos y notificaciones pendientes de autorización o revisión.',
            parameters: {
              type: 'OBJECT',
              properties: {}
            }
          },
          {
            name: 'get_inventory_status',
            description: 'Consulta el inventario de equipos (disponibilidad, cantidades, estado excelente/operativo/dañado, y categorías como cables, cornetas, luces, pantallas, consolas).',
            parameters: {
              type: 'OBJECT',
              properties: {
                category: {
                  type: 'STRING',
                  description: 'Categoría opcional a filtrar (ej. "Cables", "Cornetas", "Luces", "Microfonos", "Consolas")'
                },
                status: {
                  type: 'STRING',
                  enum: %w[Excelente Operativo Dañado],
                  description: 'Estado físico del equipo para filtrar'
                },
                search_query: {
                  type: 'STRING',
                  description: 'Nombre o término de búsqueda del equipo (ej. "xlr", "shure", "jbl", "pantalla")'
                }
              }
            }
          },
          {
            name: 'get_workshop_status',
            description: 'Consulta el taller y área de reparaciones/mantenimiento (equipos en reparación, costo acumulado, historial técnico y averías reportadas).',
            parameters: {
              type: 'OBJECT',
              properties: {
                status_filter: {
                  type: 'STRING',
                  enum: %w[active pending in_repair fixed discarded all],
                  description: 'Filtro de estado: "active" (en taller/reparación), "fixed" (reparados), "discarded" (descartados) o "all". Por defecto es "active".'
                },
                item_name: {
                  type: 'STRING',
                  description: 'Nombre del equipo a consultar en el taller (opcional)'
                }
              }
            }
          },
          {
            name: 'record_maintenance_entry',
            description: 'Registra el ingreso de un equipo averiado al taller o actualiza el estado de una reparación, especificando la falla y el costo.',
            parameters: {
              type: 'OBJECT',
              properties: {
                item_name: {
                  type: 'STRING',
                  description: 'Nombre del equipo que entra al taller (ej. "Corneta JBL", "Cable XLR 10m")'
                },
                description: {
                  type: 'STRING',
                  description: 'Descripción detallada de la falla o trabajo a realizar (ej. "Falso contacto en conector XLR", "Cono de bajo quemado")'
                },
                cost: {
                  type: 'NUMBER',
                  description: 'Costo estimado o pagado por la reparación en USD'
                },
                status: {
                  type: 'STRING',
                  enum: %w[pending in_repair fixed discarded],
                  description: 'Estado del mantenimiento. Por defecto es "in_repair".'
                }
              },
              required: %w[item_name description]
            }
          },
          {
            name: 'get_packages_and_upsells',
            description: 'Consulta los paquetes de shows predefinidos (PresetBudgets), catálogo de servicios adicionales / upsells (máquinas de humo, sparkulas, subwoofers, horas extra) y kits de equipos.',
            parameters: {
              type: 'OBJECT',
              properties: {
                filter: {
                  type: 'STRING',
                  enum: %w[all upsells preset_budgets kits client_requests],
                  description: 'Filtro para ver solo upsells, solo paquetes de shows, solo kits de equipos o todo el catálogo.'
                }
              }
            }
          },
          {
            name: 'get_monthly_comparative_report',
            description: 'Genera un reporte financiero y operativo comparativo profundo entre dos meses (por defecto este mes vs el mes anterior). Analiza cobranzas de shows, total facturado, gastos de caja en efectivo, nómina de músicos, gastos en taller, saldo neto y porcentajes de variación (% delta).',
            parameters: {
              type: 'OBJECT',
              properties: {
                target_month: {
                  type: 'STRING',
                  description: 'Mes a evaluar (ej. "current", "este mes", "2026-11", "noviembre"). Por defecto es el mes actual.'
                },
                compare_month: {
                  type: 'STRING',
                  description: 'Mes con el cual comparar (ej. "previous", "mes anterior", "2026-10", "octubre"). Por defecto es el mes anterior.'
                }
              }
            }
          },
          {
            name: 'get_company_area_overview',
            description: 'Consulta el estado de otras áreas clave de la empresa: metas de reinversión/ahorro, lista de compras de equipos pendientes y presupuestos emitidos a clientes.',
            parameters: {
              type: 'OBJECT',
              properties: {
                area: {
                  type: 'STRING',
                  enum: %w[all goals shopping quotes],
                  description: 'Área específica a consultar: "goals" (metas de ahorro), "shopping" (lista de compras de equipos), "quotes" (cotizaciones enviadas) o "all".'
                }
              }
            }
          },
          {
            name: 'search_gigs_schedule',
            description: 'Busca shows/eventos en la agenda de la empresa en tiempo real por fecha exacta, día del mes (ej. día 19), rango de fechas, mes, cliente, ubicación o shows sin personal asignado. Úsala SIEMPRE antes de responder sobre disponibilidad o eventos en una fecha.',
            parameters: {
              type: 'OBJECT',
              properties: {
                date: {
                  type: 'STRING',
                  description: 'Fecha exacta en formato YYYY-MM-DD (ej. 2026-12-19).'
                },
                day_of_month: {
                  type: 'INTEGER',
                  description: 'Número del día del mes (1 al 31) cuando el usuario pregunta por un día sin especificar el mes (ej. "¿tenemos algo el 19?").'
                },
                month: {
                  type: 'INTEGER',
                  description: 'Número de mes (1 al 12).'
                },
                year: {
                  type: 'INTEGER',
                  description: 'Año (ej. 2026).'
                },
                start_date: {
                  type: 'STRING',
                  description: 'Fecha inicio de rango YYYY-MM-DD.'
                },
                end_date: {
                  type: 'STRING',
                  description: 'Fecha fin de rango YYYY-MM-DD.'
                },
                query: {
                  type: 'STRING',
                  description: 'Búsqueda por nombre de cliente, ubicación o detalles del evento.'
                },
                only_unstaffed: {
                  type: 'BOOLEAN',
                  description: 'Si es true, devuelve solo shows próximos que aún no tienen músicos o personal asignado.'
                },
                include_past: {
                  type: 'BOOLEAN',
                  description: 'Si es true, incluye shows pasados además de los futuros.'
                }
              }
            }
          },
          {
            name: 'assign_staff_or_combo_to_gig',
            description: 'Asigna un Combo de Banda guardado (ej. Marquez Música) o una lista de trabajadores/músicos a un evento o show existente.',
            parameters: {
              type: 'OBJECT',
              properties: {
                gig_id: {
                  type: 'INTEGER',
                  description: 'ID directo del show.'
                },
                gig_date: {
                  type: 'STRING',
                  description: 'Fecha del show en formato YYYY-MM-DD (si no se indica ID).'
                },
                gig_query: {
                  type: 'STRING',
                  description: 'Nombre del cliente o lugar del show para identificarlo.'
                },
                combo_name: {
                  type: 'STRING',
                  description: 'Nombre del Combo de Banda guardado a aplicar (ej. Marquez Música).'
                },
                staff_members: {
                  type: 'ARRAY',
                  description: 'Lista opcional de trabajadores individuales a asignar con su monto acordado.',
                  items: {
                    type: 'OBJECT',
                    properties: {
                      name: { type: 'STRING', description: 'Nombre del músico o trabajador' },
                      agreed_amount: { type: 'NUMBER', description: 'Pago acordado en USD' }
                    }
                  }
                }
              }
            }
          }
        ]
      }
    ]
  end

  # ==========================================
  # EJECUCIÓN DE HERRAMIENTAS (TOOL RUNNER)
  # ==========================================

  def execute_tool(tool_name, args)
    case tool_name
    when 'record_cash_adjustment'
      tool_record_cash_adjustment(args)
    when 'create_gig'
      tool_create_gig(args)
    when 'record_gig_payment'
      tool_record_gig_payment(args)
    when 'record_employee_payment'
      tool_record_employee_payment(args)
    when 'get_worker_balances'
      tool_get_worker_balances(args)
    when 'get_financial_and_operational_status'
      tool_get_financial_status(args)
    when 'approve_payment'
      tool_approve_payment(args)
    when 'reject_payment'
      tool_reject_payment(args)
    when 'get_pending_approvals'
      tool_get_pending_approvals(args)
    when 'get_inventory_status'
      tool_get_inventory_status(args)
    when 'get_workshop_status'
      tool_get_workshop_status(args)
    when 'record_maintenance_entry'
      tool_record_maintenance_entry(args)
    when 'get_packages_and_upsells'
      tool_get_packages_and_upsells(args)
    when 'get_monthly_comparative_report'
      tool_get_monthly_comparative_report(args)
    when 'get_company_area_overview'
      tool_get_company_area_overview(args)
    when 'search_gigs_schedule'
      tool_search_gigs_schedule(args)
    when 'assign_staff_or_combo_to_gig'
      tool_assign_staff_or_combo_to_gig(args)
    else
      { success: false, message: "Herramienta desconocida: #{tool_name}" }
    end
  rescue StandardError => e
    Rails.logger.error("[GeminiService#execute_tool] Error ejecutando #{tool_name}: #{e.message}")
    { success: false, message: "Error al ejecutar #{tool_name}: #{e.message}" }
  end

  def tool_record_cash_adjustment(args)
    unless company.cash_fund_enabled?
      return {
        success: false,
        message: "ℹ️ La Caja General / Fondo Base está desactivada en tu empresa. Si deseas registrar movimientos de caja, actívala primero en Métricas / Finanzas o Métodos de Pago."
      }
    end

    type = args['adjustment_type'].to_s == 'deposit' ? :deposit : :withdrawal
    amount = args['amount'].to_f
    desc = args['description'].to_s.strip
    date = parse_date(args['date']) || Date.current

    adjustment = company.cash_adjustments.create!(
      user: user,
      adjustment_type: type,
      amount: amount,
      description: desc,
      date: date,
      currency: 'USD',
      status: 'approved'
    )

    new_balance = calculate_current_cash_balance
    action_type_label = type == :deposit ? 'Ingreso registrado en Caja' : 'Gasto/Retiro registrado en Caja'
    emoji = type == :deposit ? '💵' : '💸'

    {
      success: true,
      message: "#{emoji} #{action_type_label}: $#{sprintf('%.2f', amount)} USD por concepto de '#{desc}'. Nuevo saldo en caja: $#{sprintf('%.2f', new_balance)} USD.",
      new_balance: new_balance,
      card: {
        type: 'cash_adjustment',
        title: "#{emoji} #{action_type_label}",
        amount: "$#{sprintf('%.2f', amount)} USD",
        description: desc,
        date: date.strftime('%d/%m/%Y'),
        url: "/caja"
      }
    }
  end

  def tool_create_gig(args)
    ActiveRecord::Base.transaction do
      client_name = args['client_name'].to_s.strip
      client = find_or_create_client(client_name, args['client_phone'], args['client_email'])

      gig_date = parse_date(args['date']) || Date.current
      total_amount = args['amount'].to_f

      gig = company.gigs.create!(
        client: client,
        date: gig_date,
        amount: total_amount,
        currency: 'USD',
        location: args['location'].presence || 'Por definir',
        details: args['notes'].presence || 'Agendado con Gig IA Copilot',
        start_time: args['start_time'].presence,
        end_time: args['end_time'].presence
      )

      # 1. Registrar anticipo si fue provisto
      advance_amount = args['advance_amount'].to_f
      if advance_amount.positive?
        gig.gig_payments.create!(
          amount: advance_amount,
          currency: 'USD',
          date_paid: Date.current,
          is_advance: true,
          payment_method: args['advance_payment_method'].presence || 'cash',
          payer_name: client.name,
          category: 'other',
          status: 'approved',
          notes: 'Anticipo inicial registrado vía Gig IA Copilot'
        )
      end

      # 2. Asignar músicos o staff si se mencionaron
      assigned_names = []
      if args['staff_names'].is_a?(Array) && args['staff_names'].any?
        args['staff_names'].each do |name|
          w = find_or_create_worker(name)
          if w.present?
            gig.staff_assignments.find_or_create_by!(user: w) do |sa|
              sa.agreed_amount = 0.0
            end
            assigned_names << w.display_name
          end
        end
      end

      remaining = gig.remaining_amount
      assigned_text = assigned_names.any? ? " Staff asignado: #{assigned_names.join(', ')}." : ""
      advance_text = advance_amount.positive? ? " Anticipo de $#{sprintf('%.2f', advance_amount)} registrado." : ""

      {
        success: true,
        message: "🎸 Show agendado con éxito para #{client.name} el #{gig_date.strftime('%d/%m/%Y')} por $#{sprintf('%.2f', total_amount)} USD.#{advance_text}#{assigned_text} Saldo pendiente: $#{sprintf('%.2f', remaining)} USD.",
        gig_id: gig.id,
        card: {
          type: 'gig_created',
          title: "🎸 Show Agendado: #{client.name}",
          amount: "$#{sprintf('%.2f', total_amount)} USD",
          details: "#{gig_date.strftime('%d/%m/%Y')} | #{gig.location}#{advance_text}",
          url: "/gigs/#{gig.id}"
        }
      }
    end
  end

  def tool_record_gig_payment(args)
    search_term = args['client_or_gig'].to_s.strip
    gig = find_gig_by_search(search_term)

    unless gig
      return { success: false, message: "No pude encontrar ningún show activo o reciente para '#{search_term}'." }
    end

    amount = args['amount'].to_f
    date_paid = parse_date(args['date_paid']) || Date.current
    payment_method = args['payment_method'].presence || 'cash'
    is_advance = args['is_advance'] == true
    notes = args['notes'].presence || 'Abono registrado vía Gig IA Copilot'

    payment = gig.gig_payments.create!(
      amount: amount,
      currency: 'USD',
      date_paid: date_paid,
      is_advance: is_advance,
      payment_method: payment_method,
      payer_name: gig.client_display_name,
      category: 'other',
      status: 'approved',
      notes: notes
    )

    remaining = gig.remaining_amount
    status_label = gig.paid_in_full? ? "¡SHOW SALDADO POR COMPLETO! 🎉" : "Saldo pendiente: $#{sprintf('%.2f', remaining)} USD."

    {
      success: true,
      message: "💳 Abono de $#{sprintf('%.2f', amount)} USD registrado para el show de #{gig.client_display_name}. #{status_label}",
      card: {
        type: 'payment_recorded',
        title: "💳 Abono Registrado ($#{sprintf('%.2f', amount)} USD)",
        amount: "$#{sprintf('%.2f', amount)} USD",
        details: "#{gig.client_display_name} - #{status_label}",
        url: "/gigs/#{gig.id}"
      }
    }
  end

  def tool_record_employee_payment(args)
    worker_name = args['worker_name'].to_s.strip
    worker = find_worker_by_search(worker_name)
    unless worker
      return { success: false, message: "No pude encontrar al músico o trabajador '#{worker_name}'." }
    end

    amount = args['amount'].to_f
    date_paid = parse_date(args['date_paid']) || Date.current
    payment_method = args['payment_method'].presence || 'cash'
    notes = args['notes'].presence || 'Pago de nómina registrado vía GigAI Copilot'

    gig = nil
    if args['gig_id_or_client'].present?
      gig = find_gig_by_search(args['gig_id_or_client'])
    end

    payment = company.employee_payments.create!(
      user: worker,
      gig: gig,
      amount: amount,
      expected_amount: amount,
      date_paid: date_paid,
      payment_method: payment_method,
      status: 'approved',
      funding_source: 'payroll_fund',
      notes: notes
    )

    new_balance = calculate_current_cash_balance
    gig_info = gig ? " para el show de #{gig.client_display_name}" : ""

    {
      success: true,
      message: "💵 Pago de nómina de $#{sprintf('%.2f', amount)} USD registrado para #{worker.display_name}#{gig_info}. Descontado del Fondo General. Saldo disponible actual en caja: $#{sprintf('%.2f', new_balance)} USD.",
      new_balance: new_balance,
      card: {
        type: 'employee_payment',
        title: "💵 Pago a Músico: #{worker.display_name}",
        amount: "-$#{sprintf('%.2f', amount)} USD",
        details: "#{date_paid.strftime('%d/%m/%Y')} | #{payment_method}#{gig_info}",
        url: "/employee_payments"
      }
    }
  end

  def tool_get_worker_balances(_args)
    metrics = WorkerBalanceService.build_metrics_for_company(company) rescue []
    with_balance = metrics.select { |m| m[:past_balance].to_f > 0 }
    total_owed = with_balance.sum { |m| m[:past_balance].to_f }.round(2)

    details_list = with_balance.map do |m|
      "• #{m[:worker]&.display_name}: $#{sprintf('%.2f', m[:past_balance].to_f)} USD pendiente"
    end

    msg = if total_owed.positive?
            "👥 Tienes compromisos pendientes con #{with_balance.count} músico(s) por un total de $#{sprintf('%.2f', total_owed)} USD:\n#{details_list.join("\n")}"
          else
            "✅ ¡Excelente! No tienes pagos pendientes con ningún músico en este momento."
          end

    {
      success: true,
      message: msg,
      total_owed: total_owed,
      workers: details_list,
      card: {
        type: 'worker_balances',
        title: "👥 Balances con Músicos",
        amount: "$#{sprintf('%.2f', total_owed)} USD",
        details: total_owed.positive? ? "#{with_balance.count} músico(s) con saldo pendiente" : "Cuentas al día con todo el equipo",
        url: "/employee_payments"
      }
    }
  end

  def tool_get_financial_status(_args)
    diagnostic = run_diagnostic
    {
      success: true,
      cash_balance: diagnostic[:cash_balance],
      alerts_count: diagnostic[:diagnostic_items].count,
      diagnostic_summary: diagnostic[:diagnostic_items].map { |d| "#{d[:title]}: #{d[:description]}" }.join(" | ")
    }
  end

  def tool_approve_payment(args)
    approve_all = args['approve_all'] == true || args['payment_type'] == 'all'
    target_name = args['worker_or_client_name'].to_s.strip.downcase
    payment_id = args['payment_id'].to_i

    approved_items = []

    # 1. Caso: Autorizar todos los pagos y abonos pendientes
    if approve_all
      company.employee_payments.pending_approval.find_each do |ep|
        approve_single_employee_payment(ep)
        approved_items << "Pago a #{ep.user&.display_name} ($#{sprintf('%.2f', ep.amount)} USD)"
      end

      GigPayment.joins(:gig).where(gigs: { company_id: company.id }).pending_approval.find_each do |gp|
        approve_single_gig_payment(gp)
        approved_items << "Abono de #{gp.payer_name || gp.gig&.client_display_name} ($#{sprintf('%.2f', gp.amount)} USD)"
      end

      if approved_items.empty?
        return { success: true, message: "No había ningún pago ni abono pendiente por autorizar en este momento." }
      end

      new_balance = calculate_current_cash_balance
      balance_suffix = company.cash_fund_enabled? ? "\n\nSaldo actual en Caja General: $#{sprintf('%.2f', new_balance)} USD." : ""
      return {
        success: true,
        message: "✅ ¡Listos todos! Se autorizaron con éxito #{approved_items.count} pagos y abonos pendientes:\n#{approved_items.map { |i| "• #{i}" }.join("\n")}#{balance_suffix}",
        new_balance: new_balance,
        card: {
          type: 'payment_approved',
          title: "✅ #{approved_items.count} Pagos Autorizados",
          amount: "Múltiples",
          details: approved_items.join(', '),
          url: "/employee_payments"
        }
      }
    end

    # 2. Buscar pago específico (por ID o por nombre)
    employee_payment = nil
    gig_payment = nil

    if payment_id.positive?
      employee_payment = company.employee_payments.pending_approval.find_by(id: payment_id)
      gig_payment = GigPayment.joins(:gig).where(gigs: { company_id: company.id }).pending_approval.find_by(id: payment_id) unless employee_payment
    end

    if target_name.present? && !employee_payment && !gig_payment
      # Buscar en pagos a músicos por nombre o correo
      employee_payment = company.employee_payments.pending_approval.joins(:user)
                                .where('LOWER(users.name) LIKE ? OR LOWER(users.email) LIKE ?', "%#{target_name}%", "%#{target_name}%")
                                .order(created_at: :desc).first

      # Si no, buscar en abonos de clientes
      unless employee_payment
        gig_payment = GigPayment.joins(:gig).where(gigs: { company_id: company.id }).pending_approval
                                .where('LOWER(payer_name) LIKE ? OR LOWER(gigs.client_email) LIKE ?', "%#{target_name}%", "%#{target_name}%")
                                .order(created_at: :desc).first
      end
    end

    # Si no se pasó ni ID ni nombre, pero hay un único pago pendiente, tomarlo automáticamente
    if !employee_payment && !gig_payment && target_name.blank? && payment_id.zero?
      pending_eps = company.employee_payments.pending_approval
      pending_gps = GigPayment.joins(:gig).where(gigs: { company_id: company.id }).pending_approval
      if pending_eps.count == 1 && pending_gps.count.zero?
        employee_payment = pending_eps.first
      elsif pending_gps.count == 1 && pending_eps.count.zero?
        gig_payment = pending_gps.first
      end
    end

    if employee_payment
      approve_single_employee_payment(employee_payment)
      new_balance = calculate_current_cash_balance
      worker_name = employee_payment.user&.display_name
      amount_str = sprintf('%.2f', employee_payment.amount)

      balance_suffix = company.cash_fund_enabled? ? "\n\nSaldo actual disponible en Caja General: $#{sprintf('%.2f', new_balance)} USD." : ""

      {
        success: true,
        message: "✅ ¡Pago autorizado con éxito! Se aprobó el reporte de **#{worker_name}** por **$#{amount_str} USD** (#{employee_payment.payment_method.presence || 'Efectivo'}). El saldo del músico ha sido actualizado y se le notificó la confirmación.#{balance_suffix}",
        new_balance: new_balance,
        card: {
          type: 'payment_approved',
          title: "✅ Pago Autorizado: #{worker_name}",
          amount: "$#{amount_str} USD",
          details: "#{employee_payment.payment_method.presence || 'Efectivo'} • Fecha: #{employee_payment.date_paid&.strftime('%d/%m/%Y')}",
          url: "/employee_payments"
        }
      }
    elsif gig_payment
      approve_single_gig_payment(gig_payment)
      new_balance = calculate_current_cash_balance
      payer_name = gig_payment.payer_name || gig_payment.gig&.client_display_name
      amount_str = sprintf('%.2f', gig_payment.amount)

      balance_suffix = company.cash_fund_enabled? ? " El dinero ya está sumado a la Caja General.\n\nSaldo actual en Caja: $#{sprintf('%.2f', new_balance)} USD." : ""

      {
        success: true,
        message: "✅ ¡Abono autorizado con éxito! Se aprobó el comprobante de **#{payer_name}** por **$#{amount_str} USD** para el show de #{gig_payment.gig&.client_display_name}.#{balance_suffix}",
        new_balance: new_balance,
        card: {
          type: 'payment_approved',
          title: "✅ Abono Autorizado: #{payer_name}",
          amount: "$#{amount_str} USD",
          details: "Show: #{gig_payment.gig&.client_display_name}",
          url: "/gigs/#{gig_payment.gig_id}"
        }
      }
    else
      {
        success: false,
        message: "No encontré ningún pago o abono pendiente de autorización que coincida con '#{target_name.presence || payment_id}'."
      }
    end
  end

  def approve_single_employee_payment(ep)
    ActiveRecord::Base.transaction do
      ep.funding_source = 'payroll_fund' if ep.funding_source.blank?
      ep.status = 'approved'
      ep.approved_at = Time.current
      ep.save!
    end

    # Notificar al trabajador
    target_area = ep.user&.musician? ? 'musicians' : 'staffs'
    amount_formatted = "$#{sprintf('%.2f', ep.amount)}"
    show_label = ep.gig.present? ? (ep.gig.client&.name || "Show del #{ep.gig.date&.strftime('%d/%m/%Y')}") : "Pago general"

    AppNotification.create(
      company: company,
      sender: user,
      recipient: ep.user,
      target_area: target_area,
      notification_type: 'payment_alert',
      title: "✅ Pago Confirmado",
      message: "Tu reporte de pago de #{amount_formatted} (#{show_label}) ha sido confirmado y aprobado por el líder vía GigAI Copilot. Tu balance ha sido actualizado.",
      action_url: "/my_payments"
    ) rescue nil

    # Marcar como leída la notificación de este reporte en el buzón del líder
    if ep.user.present?
      notifs = AppNotification.for_user(user).unread_by(user).where(sender_id: ep.user_id, notification_type: 'payment_alert')
      notifs.each { |n| n.mark_as_read_by!(user) rescue nil }
    end
  end

  def approve_single_gig_payment(gp)
    gp.audit_reason = "Aprobación de abono por #{user.display_name} vía GigAI Copilot"
    gp.approved_at = Time.current
    gp.approved_by = user
    gp.status = 'approved'
    gp.save!

    # Marcar como leída la notificación correspondiente si existía
    notifs = AppNotification.for_user(user).unread_by(user).where("action_url LIKE ?", "%/gigs/#{gp.gig_id}%")
    notifs.each { |n| n.mark_as_read_by!(user) rescue nil }
  end

  def tool_reject_payment(args)
    target_name = args['worker_or_client_name'].to_s.strip.downcase
    payment_id = args['payment_id'].to_i
    reason = args['reason'].presence || "Rechazado por el líder vía GigAI Copilot."

    employee_payment = nil
    if payment_id.positive?
      employee_payment = company.employee_payments.pending_approval.find_by(id: payment_id)
    end
    if target_name.present? && !employee_payment
      employee_payment = company.employee_payments.pending_approval.joins(:user)
                                .where('LOWER(users.name) LIKE ?', "%#{target_name}%")
                                .order(created_at: :desc).first
    end
    if !employee_payment && target_name.blank? && payment_id.zero?
      employee_payment = company.employee_payments.pending_approval.first
    end

    if employee_payment
      employee_payment.status = 'rejected'
      employee_payment.rejection_reason = reason
      employee_payment.save!

      target_area = employee_payment.user&.musician? ? 'musicians' : 'staffs'
      amount_formatted = "$#{sprintf('%.2f', employee_payment.amount)}"

      AppNotification.create(
        company: company,
        sender: user,
        recipient: employee_payment.user,
        target_area: target_area,
        notification_type: 'urgent',
        title: "❌ Reporte de Pago Rechazado",
        message: "Tu reporte de pago de #{amount_formatted} no fue aceptado: #{reason}",
        action_url: "/my_payments"
      ) rescue nil

      notifs = AppNotification.for_user(user).unread_by(user).where(sender_id: employee_payment.user_id, notification_type: 'payment_alert')
      notifs.each { |n| n.mark_as_read_by!(user) rescue nil }

      {
        success: true,
        message: "❌ El reporte de pago de **#{employee_payment.user&.display_name}** por **$#{amount_formatted} USD** fue rechazado. Se le notificó con el motivo: '#{reason}'.",
        card: {
          type: 'payment_rejected',
          title: "❌ Pago Rechazado: #{employee_payment.user&.display_name}",
          amount: "$#{amount_formatted} USD",
          details: "Motivo: #{reason}",
          url: "/employee_payments"
        }
      }
    else
      { success: false, message: "No encontré ningún reporte de pago pendiente para rechazar." }
    end
  end

  def tool_get_pending_approvals(_args)
    pending_worker_reports = company.employee_payments.pending_approval.includes(:user, :gig).order(created_at: :desc)
    pending_client_abonos = GigPayment.joins(:gig).where(gigs: { company_id: company.id }).pending_approval.includes(:gig).order(created_at: :desc)
    unread_notifs = AppNotification.for_user(user).unread_by(user).recent_first.limit(5) rescue []

    worker_items = pending_worker_reports.map do |ep|
      "• ⏳ **#{ep.user&.display_name}** reportó **$#{sprintf('%.2f', ep.amount)} USD** vía #{ep.payment_method.presence || 'Efectivo'} el #{ep.date_paid&.strftime('%d/%m/%Y')}#{ep.notes.present? ? " (Nota: #{ep.notes})" : ""}"
    end

    client_items = pending_client_abonos.map do |gp|
      "• 💳 **#{gp.payer_name || gp.gig&.client_display_name}** abonó **$#{sprintf('%.2f', gp.amount)} USD** para el show de #{gp.gig&.client_display_name}"
    end

    notif_items = unread_notifs.map do |n|
      "• 🔔 **#{n.title}**: #{n.message.to_s.truncate(100)}"
    end

    total_pending_count = worker_items.count + client_items.count

    summary_text = if total_pending_count.positive?
      parts = []
      parts << "Tienes **#{worker_items.count} reporte(s) de músicos** pendientes de autorizar:\n#{worker_items.join("\n")}" if worker_items.any?
      parts << "Tienes **#{client_items.count} comprobante(s) de clientes** pendientes de confirmar:\n#{client_items.join("\n")}" if client_items.any?
      parts << "Otras notificaciones sin leer:\n#{notif_items.join("\n")}" if notif_items.any?
      parts << "💡 *Puedes decirme 'Autoriza el pago de [Nombre]' o 'Autoriza todos los pagos' y lo haré al instante.*"
      parts.join("\n\n")
    else
      "✅ ¡No tienes pagos ni abonos pendientes de autorizar! Todo está al día."
    end

    {
      success: true,
      pending_count: total_pending_count,
      message: summary_text,
      worker_reports: worker_items,
      client_abonos: client_items,
      unread_notifications: notif_items
    }
  end

  # ==========================================
  # HERRAMIENTAS DE INVENTARIO Y TALLER
  # ==========================================

  def tool_get_inventory_status(args)
    category = args['category'].to_s.strip
    status_filter = args['status'].to_s.strip
    query = args['search_query'].to_s.strip.downcase

    scope = company.items.includes(:inventory_items)
    scope = scope.where('LOWER(category) = ?', category.downcase) if category.present?
    scope = scope.where(status: status_filter) if status_filter.present?
    if query.present?
      scope = scope.where('LOWER(name) LIKE ? OR LOWER(sub_category) LIKE ? OR LOWER(category) LIKE ?', "%#{query}%", "%#{query}%", "%#{query}%")
    end

    items = scope.order(category: :asc, name: :asc).limit(40)
    total_company_items = company.items.count
    damaged_total = company.items.where(status: 'Dañado').count
    operativo_total = company.items.where(status: ['Operativo', 'Excelente']).count

    lines = items.map do |item|
      "• **#{item.name}** (#{item.category || 'General'}#{item.sub_category.present? ? " - #{item.sub_category}" : ''}): Total: #{item.total_count} (Disponibles: #{item.available_count}, Dañados: #{item.damaged_count}, Taller: #{item.maintenance_count}) | Estado: #{item.status}"
    end

    summary = if items.empty?
      "📦 No se encontraron equipos en inventario que coincidan con la búsqueda."
    else
      "📦 **Inventario de Equipos (#{items.count} resultados):**\n\n#{lines.join("\n")}\n\n" \
      "📊 **Balance Global:** #{total_company_items} equipos registrados en total (#{operativo_total} operativos/excelentes, #{damaged_total} con daños/alerta)."
    end

    {
      success: true,
      total_listed: items.count,
      message: summary,
      card: {
        type: 'inventory_status',
        title: "📦 Inventario de Equipos",
        amount: "#{operativo_total}/#{total_company_items} Operativos",
        details: "#{damaged_total} con daños o en taller • #{company.items.pluck(:category).compact.uniq.count} categorías",
        url: "/items"
      }
    }
  end

  def tool_get_workshop_status(args)
    status_filter = args['status_filter'].to_s.strip.downcase
    item_name = args['item_name'].to_s.strip.downcase

    scope = MaintenanceRecord.joins(:item).where(items: { company_id: company.id }).includes(:item)

    case status_filter
    when 'pending'
      scope = scope.where(status: :pending)
    when 'in_repair'
      scope = scope.where(status: :in_repair)
    when 'fixed'
      scope = scope.where(status: :fixed)
    when 'discarded'
      scope = scope.where(status: :discarded)
    when 'all'
      # sin filtro
    else
      scope = scope.where(status: [:pending, :in_repair])
    end

    if item_name.present?
      scope = scope.where('LOWER(items.name) LIKE ?', "%#{item_name}%")
    end

    records = scope.order(created_at: :desc).limit(20)
    total_spent_in_repairs = MaintenanceRecord.joins(:item).where(items: { company_id: company.id }).sum(:cost).to_f
    active_repairs_count = MaintenanceRecord.joins(:item).where(items: { company_id: company.id }, status: [:pending, :in_repair]).count

    lines = records.map do |mr|
      item_title = mr.item&.name || "Equipo ##{mr.item_id}"
      cost_str = "$#{sprintf('%.2f', mr.cost)} USD"
      date_str = mr.started_at&.strftime('%d/%m/%Y') || mr.created_at.strftime('%d/%m/%Y')
      status_label = case mr.status
                     when 'pending' then '⏳ Pendiente'
                     when 'in_repair' then '🔧 En reparación'
                     when 'fixed' then '✅ Reparado'
                     when 'discarded' then '🗑️ Descartado'
                     else mr.status
                     end
      "• **#{item_title}** [#{status_label}] | Costo: #{cost_str} | Desde: #{date_str} | Falla: #{mr.description}"
    end

    summary = if records.empty?
      "🛠️ **Taller y Mantenimiento:**\nNo hay equipos registrados bajo este criterio. Actualmente hay #{active_repairs_count} equipos activos en reparación."
    else
      "🛠️ **Taller y Mantenimiento (#{records.count} registros):**\n\n#{lines.join("\n")}\n\n" \
      "💰 Total histórico invertido en reparaciones: **$#{sprintf('%.2f', total_spent_in_repairs)} USD**."
    end

    {
      success: true,
      total_listed: records.count,
      active_repairs_count: active_repairs_count,
      message: summary,
      card: {
        type: 'workshop_status',
        title: "🛠️ Taller y Reparaciones",
        amount: "#{active_repairs_count} en taller",
        details: "Gasto acumulado: $#{sprintf('%.2f', total_spent_in_repairs)} USD",
        url: "/maintenance_records"
      }
    }
  end

  def tool_record_maintenance_entry(args)
    item_name = args['item_name'].to_s.strip
    desc = args['description'].to_s.strip
    cost = args['cost'].to_f
    status_param = args['status'].to_s.strip.downcase
    status_enum = case status_param
                  when 'fixed' then :fixed
                  when 'discarded' then :discarded
                  when 'pending' then :pending
                  else :in_repair
                  end

    item = company.items.where('LOWER(name) LIKE ?', "%#{item_name.downcase}%").first
    unless item
      return { success: false, message: "No encontré en el inventario ningún equipo llamado '#{item_name}'." }
    end

    record = MaintenanceRecord.create!(
      item: item,
      description: desc.presence || "Ingreso al taller por mantenimiento reportado vía GigAI Copilot",
      cost: [cost, 0.0].max,
      status: status_enum,
      started_at: Date.current
    )

    item.sync_status_from_inventory!

    status_label = status_enum == :in_repair ? "en reparación" : status_enum.to_s
    cost_str = "$#{sprintf('%.2f', record.cost)} USD"
    {
      success: true,
      message: "🛠️ ¡Equipo enviado al taller con éxito!\n• **Equipo:** #{item.name}\n• **Estado:** #{status_label}\n• **Costo asignado:** #{cost_str}\n• **Falla:** #{record.description}.",
      card: {
        type: 'workshop_status',
        title: "🛠️ Ingreso a Taller: #{item.name}",
        amount: cost_str,
        details: record.description.to_s.truncate(80),
        url: "/maintenance_records"
      }
    }
  end

  # ==========================================
  # PAQUETES Y UPSELLS
  # ==========================================

  def tool_get_packages_and_upsells(args)
    filter = args['filter'].to_s.strip.downcase

    upsells = StandardUpsell.where(company_id: [company.id, nil]).active_catalog
    packages = company.preset_budgets.order(position: :asc, created_at: :asc)
    kits = company.kits.includes(kit_items: :item)
    client_requests = GigUpsellRequest.where(company_id: company.id).order(created_at: :desc).limit(10)

    parts = []

    if %w[all upsells ''].include?(filter)
      upsell_lines = upsells.map do |u|
        "• #{u.emoji} **#{u.title}**: $#{sprintf('%.2f', u.price)} #{u.currency}#{u.description.present? ? " - #{u.description.truncate(90)}" : ''}"
      end
      parts << "✨ **Catálogo de Servicios Adicionales (Upsells):**\n#{upsell_lines.join("\n")}" if upsell_lines.any?
    end

    if %w[all preset_budgets packages ''].include?(filter)
      pkg_lines = packages.map do |p|
        "• 🎸 **#{p.title}**: $#{sprintf('%.2f', p.price)} #{p.currency}#{p.description.present? ? " - #{p.description.truncate(90)}" : ''}"
      end
      parts << "📦 **Paquetes y Presupuestos Predefinidos de Shows:**\n#{pkg_lines.join("\n")}" if pkg_lines.any?
    end

    if %w[all kits ''].include?(filter)
      kit_lines = kits.map do |k|
        gear = k.kit_items.map { |ki| "#{ki.item&.name} (x#{ki.quantity})" }.join(', ')
        "• 🎛️ **Kit '#{k.name}'**: #{gear.presence || 'Sin equipos asignados'}"
      end
      parts << "🧰 **Kits de Equipos para Shows:**\n#{kit_lines.join("\n")}" if kit_lines.any?
    end

    if %w[all client_requests ''].include?(filter) && client_requests.any?
      req_lines = client_requests.map do |cr|
        "• #{cr.emoji} **#{cr.title}** para show de #{cr.gig&.client_display_name} | $#{cr.price} USD | Estado: #{cr.status.upcase}"
      end
      parts << "📋 **Solicitudes Recientes de Upsells por Clientes:**\n#{req_lines.join("\n")}"
    end

    summary = parts.join("\n\n")

    {
      success: true,
      message: summary,
      upsells_count: upsells.count,
      packages_count: packages.count,
      kits_count: kits.count,
      card: {
        type: 'packages_upsells',
        title: "✨ Paquetes & Upsells",
        amount: "#{upsells.count} Upsells Activos",
        details: "#{packages.count} Paquetes • #{kits.count} Kits de Sonido",
        url: "/standard_upsells"
      }
    }
  end

  # ==========================================
  # REPORTE COMPARATIVO MENSUAL
  # ==========================================

  def tool_get_monthly_comparative_report(args)
    target_date = parse_month_string(args['target_month'], Date.current)
    compare_date = parse_month_string(args['compare_month'], Date.current.prev_month)

    # Si por alguna razón comparan el mismo mes, forzar que compare_date sea el mes anterior
    compare_date = target_date.prev_month if target_date.year == compare_date.year && target_date.month == compare_date.month

    target_start = target_date.beginning_of_month
    target_end = target_date.end_of_month
    comp_start = compare_date.beginning_of_month
    comp_end = compare_date.end_of_month

    target_m = calculate_month_metrics(target_start, target_end)
    comp_m = calculate_month_metrics(comp_start, comp_end)

    # Variaciones porcentuales (% delta)
    delta_revenue = calc_delta(target_m[:total_collected], comp_m[:total_collected])
    delta_contracted = calc_delta(target_m[:gigs_amount], comp_m[:gigs_amount])
    delta_gigs = calc_delta(target_m[:gigs_count], comp_m[:gigs_count])
    delta_cash_expenses = calc_delta(target_m[:cash_withdrawals], comp_m[:cash_withdrawals])
    delta_payroll = calc_delta(target_m[:payroll_paid], comp_m[:payroll_paid])
    delta_maintenance = calc_delta(target_m[:maintenance_cost], comp_m[:maintenance_cost])
    delta_net = calc_delta(target_m[:net_cashflow], comp_m[:net_cashflow])

    target_label = month_label_es(target_date)
    compare_label = month_label_es(compare_date)

    summary_text = <<~REPORT
      📊 **Reporte Comparativo: #{target_label} vs. #{compare_label}**

      💰 **1. Ingresos y Cobranzas de Shows:**
      • **Recaudado en Shows:** $#{sprintf('%.2f', target_m[:total_collected])} USD (#{target_m[:payments_count]} cobros) vs. $#{sprintf('%.2f', comp_m[:total_collected])} USD (#{format_delta(delta_revenue)})
      • **Valor Contratado en Shows:** $#{sprintf('%.2f', target_m[:gigs_amount])} USD vs. $#{sprintf('%.2f', comp_m[:gigs_amount])} USD (#{format_delta(delta_contracted)})
      • **Cantidad de Shows:** #{target_m[:gigs_count]} shows vs. #{comp_m[:gigs_count]} shows (#{format_delta(delta_gigs)})

      💸 **2. Egresos y Salidas del Fondo General:**
      • **Nómina pagada a Músicos/Staff:** $#{sprintf('%.2f', target_m[:payroll_paid])} USD (#{target_m[:payroll_count]} pagos) vs. $#{sprintf('%.2f', comp_m[:payroll_paid])} USD (#{format_delta(delta_payroll)})
      • **Gastos Operativos en Efectivo (Caja):** $#{sprintf('%.2f', target_m[:cash_withdrawals])} USD vs. $#{sprintf('%.2f', comp_m[:cash_withdrawals])} USD (#{format_delta(delta_cash_expenses)})
      • **Gastos de Taller y Reparaciones:** $#{sprintf('%.2f', target_m[:maintenance_cost])} USD vs. $#{sprintf('%.2f', comp_m[:maintenance_cost])} USD (#{format_delta(delta_maintenance)})

      📈 **3. Flujo Neto de Efectivo (Margen de Caja):**
      • **#{target_label}:** $#{sprintf('%.2f', target_m[:net_cashflow])} USD
      • **#{compare_label}:** $#{sprintf('%.2f', comp_m[:net_cashflow])} USD
      • **Variación Neta:** #{format_delta(delta_net)}

      💡 **Diagnóstico Operativo:**
      #{generate_report_insight(target_m, comp_m, delta_revenue, delta_net)}
    REPORT

    {
      success: true,
      message: summary_text.strip,
      target_month: target_label,
      compare_month: compare_label,
      metrics: {
        target: target_m,
        compare: comp_m,
        deltas: {
          revenue: delta_revenue,
          contracted: delta_contracted,
          gigs: delta_gigs,
          payroll: delta_payroll,
          cash_expenses: delta_cash_expenses,
          net: delta_net
        }
      },
      card: {
        type: 'comparative_report',
        title: "📊 Comparativa: #{target_label} vs. #{compare_label}",
        amount: "$#{sprintf('%.2f', target_m[:net_cashflow])} USD Neto",
        details: "Cobrado: $#{sprintf('%.2f', target_m[:total_collected])} (#{format_delta(delta_revenue)}) • Nómina: $#{sprintf('%.2f', target_m[:payroll_paid])} • Shows: #{target_m[:gigs_count]}",
        url: "/financials"
      }
    }
  end

  def calculate_month_metrics(start_date, end_date)
    # Shows
    gigs_scope = company.gigs.where(date: start_date..end_date)
    gigs_count = gigs_scope.count
    gigs_amount = gigs_scope.sum(:amount).to_f
    gigs_completed = gigs_scope.where('date <= ?', Date.current).count

    # Cobranzas de shows (GigPayment aprobados)
    gp_scope = GigPayment.joins(:gig)
                         .where(gigs: { company_id: company.id }, status: 'approved')
                         .where(date_paid: start_date..end_date)
    total_collected = gp_scope.sum(:amount).to_f
    payments_count = gp_scope.count

    # Caja General (Movimientos directos en efectivo)
    cash_deposits = company.cash_adjustments.inflows.approved.where(date: start_date..end_date).sum(:amount).to_f
    cash_withdrawals = company.cash_adjustments.outflows.approved.where(date: start_date..end_date).sum(:amount).to_f

    # Nómina a músicos / personal
    ep_scope = company.employee_payments.approved
                      .where.not(funding_source: 'external_capital')
                      .where(date_paid: start_date..end_date)
    payroll_paid = ep_scope.sum(:amount).to_f
    payroll_count = ep_scope.count

    # Taller / Reparaciones iniciadas en el mes
    m_scope = MaintenanceRecord.joins(:item)
                               .where(items: { company_id: company.id })
                               .where(started_at: start_date..end_date)
    maintenance_cost = m_scope.sum(:cost).to_f

    # Totales
    total_inflow = (total_collected + cash_deposits).round(2)
    total_outflow = (cash_withdrawals + payroll_paid + maintenance_cost).round(2)
    net_cashflow = (total_inflow - total_outflow).round(2)

    {
      gigs_count: gigs_count,
      gigs_amount: gigs_amount.round(2),
      gigs_completed: gigs_completed,
      total_collected: total_collected.round(2),
      payments_count: payments_count,
      cash_deposits: cash_deposits.round(2),
      cash_withdrawals: cash_withdrawals.round(2),
      payroll_paid: payroll_paid.round(2),
      payroll_count: payroll_count,
      maintenance_cost: maintenance_cost.round(2),
      total_inflow: total_inflow,
      total_outflow: total_outflow,
      net_cashflow: net_cashflow
    }
  end

  def tool_get_company_area_overview(args)
    area = args['area'].to_s.strip.downcase

    parts = []

    # Metas de reinversión / ahorro
    if %w[all goals ''].include?(area)
      goals = company.reinvestment_goals.where(status: 'active').order(priority: :asc)
      if goals.any?
        goal_lines = goals.map do |g|
          pct = g.target_amount.to_f.positive? ? ((g.saved_amount.to_f / g.target_amount.to_f) * 100).round(1) : 0
          "• 🎯 **#{g.title}**: Ahorrado $#{sprintf('%.2f', g.saved_amount)} de $#{sprintf('%.2f', g.target_amount)} USD (#{pct}%)"
        end
        parts << "🎯 **Metas de Reinversión y Ahorro:**\n#{goal_lines.join("\n")}"
      end
    end

    # Lista de compras de equipo
    if %w[all shopping ''].include?(area)
      shopping = company.shopping_items.where(status: :pending).by_priority.limit(8)
      if shopping.any?
        shop_lines = shopping.map do |s|
          "• 🛒 **#{s.name}** (x#{s.quantity}): ~$#{sprintf('%.2f', s.total_price)} USD [Prioridad: #{s.priority.upcase}]"
        end
        parts << "🛒 **Lista de Compras de Equipos (Pendientes):**\n#{shop_lines.join("\n")}"
      end
    end

    # Presupuestos / Cotizaciones a clientes
    if %w[all quotes ''].include?(area)
      quotes = company.client_quotes.recent_first.limit(5)
      if quotes.any?
        quote_lines = quotes.map do |q|
          "• 📋 **#{q.display_client_name}**: $#{sprintf('%.2f', q.amount)} USD (#{q.package_display_title}) | Estado: #{q.status_label}"
        end
        parts << "📋 **Presupuestos y Cotizaciones Recientes:**\n#{quote_lines.join("\n")}"
      end
    end

    summary = parts.any? ? parts.join("\n\n") : "Todas las áreas consultadas se encuentran al día."

    {
      success: true,
      message: summary,
      card: {
        type: 'area_overview',
        title: "🏢 Vista General de la Empresa",
        amount: "#{company.reinvestment_goals.where(status: 'active').count} Metas Activas",
        details: "#{company.shopping_items.where(status: :pending).count} Compras pendientes • #{company.client_quotes.count} Cotizaciones",
        url: "/reinvestment_goals"
      }
    }
  end

  def parse_month_string(str, default_date)
    return default_date if str.blank? || str.downcase == 'current' || str.downcase == 'este mes'
    return default_date.prev_month if str.downcase == 'previous' || str.downcase == 'mes anterior'

    clean = str.to_s.strip.downcase

    # Formato numérico YYYY-MM
    if clean =~ /^(\d{4})-(\d{1,2})$/
      return Date.new($1.to_i, $2.to_i, 1) rescue default_date
    end

    # Meses en español
    months_es = {
      'enero' => 1, 'febrero' => 2, 'marzo' => 3, 'abril' => 4,
      'mayo' => 5, 'junio' => 6, 'julio' => 7, 'agosto' => 8,
      'septiembre' => 9, 'octubre' => 10, 'noviembre' => 11, 'diciembre' => 12
    }

    months_es.each do |m_name, m_num|
      if clean.include?(m_name)
        year_match = clean.scan(/\b(20\d\d)\b/).flatten.first
        year = year_match.present? ? year_match.to_i : default_date.year
        return Date.new(year, m_num, 1) rescue default_date
      end
    end

    Date.parse(str).beginning_of_month rescue default_date
  end

  def month_label_es(date)
    months = %w[Enero Febrero Marzo Abril Mayo Junio Julio Agosto Septiembre Octubre Noviembre Diciembre]
    "#{months[date.month - 1]} #{date.year}"
  end

  def calc_delta(curr, prev)
    c = curr.to_f
    p = prev.to_f
    return 0.0 if p.zero? && c.zero?
    return 100.0 if p.zero? && c > 0
    return -100.0 if c.zero? && p > 0
    (((c - p) / p.abs) * 100).round(1)
  end

  def format_delta(delta)
    if delta > 0
      "+#{delta}% ↗️"
    elsif delta < 0
      "#{delta}% ↘️"
    else
      "0.0% ➡️"
    end
  end

  def generate_report_insight(target_m, comp_m, delta_revenue, delta_net)
    insights = []
    if delta_revenue > 0
      insights << "Las cobranzas de shows crecieron un #{delta_revenue}% respecto al mes anterior."
    elsif delta_revenue < 0
      insights << "Las cobranzas de shows disminuyeron un #{delta_revenue.abs}% frente al mes previo."
    else
      insights << "Las cobranzas se mantuvieron estables respecto al mes previo."
    end

    if target_m[:net_cashflow] > comp_m[:net_cashflow]
      insights << "El flujo neto de caja mejoró en $#{sprintf('%.2f', target_m[:net_cashflow] - comp_m[:net_cashflow])} USD."
    elsif target_m[:net_cashflow] < comp_m[:net_cashflow]
      insights << "El margen neto de caja se redujo en $#{sprintf('%.2f', comp_m[:net_cashflow] - target_m[:net_cashflow])} USD."
    end

    if target_m[:maintenance_cost].positive?
      insights << "Se registraron $#{sprintf('%.2f', target_m[:maintenance_cost])} USD en reparaciones de taller."
    end

    insights.join(" ")
  end

  def tool_search_gigs_schedule(args)
    today = Date.current
    dias_es = %w[Domingo Lunes Martes Miércoles Jueves Viernes Sábado].freeze
    scope = company.gigs.includes(:client, :gig_payments, staff_assignments: :user)

    exact_date = parse_date(args['date'])
    day_of_month = args['day_of_month'].to_i if args['day_of_month'].present?
    month_num = args['month'].to_i if args['month'].present?
    year_num = args['year'].to_i if args['year'].present?
    start_d = parse_date(args['start_date'])
    end_d = parse_date(args['end_date'])
    query = args['query'].to_s.strip
    only_unstaffed = args['only_unstaffed'] == true || args['only_unstaffed'].to_s == 'true'
    include_past = args['include_past'] == true || args['include_past'].to_s == 'true'

    if exact_date.present?
      scope = scope.where(date: exact_date)
    elsif start_d.present? && end_d.present?
      scope = scope.where(date: start_d..end_d)
    elsif day_of_month.present? && day_of_month.between?(1, 31)
      # Buscar cualquier evento cuyo día del mes coincida (por defecto desde inicio del mes actual hacia el futuro)
      unless include_past
        scope = scope.where('gigs.date >= ?', today.beginning_of_month)
      end
      scope = scope.where('EXTRACT(DAY FROM gigs.date) = ?', day_of_month)
      scope = scope.where('EXTRACT(MONTH FROM gigs.date) = ?', month_num) if month_num.present?
      scope = scope.where('EXTRACT(YEAR FROM gigs.date) = ?', year_num) if year_num.present?
    elsif month_num.present? && month_num.between?(1, 12)
      target_year = year_num.presence || today.year
      target_start = Date.new(target_year, month_num, 1)
      scope = scope.where(date: target_start..target_start.end_of_month)
    elsif !include_past && query.blank?
      scope = scope.where('gigs.date >= ?', today)
    end

    if query.present?
      q_like = "%#{query.downcase}%"
      scope = scope.left_joins(:client).where(
        'LOWER(COALESCE(clients.name, \'\')) LIKE ? OR LOWER(COALESCE(gigs.location, \'\')) LIKE ? OR LOWER(COALESCE(gigs.details, \'\')) LIKE ? OR LOWER(COALESCE(gigs.client_email, \'\')) LIKE ?',
        q_like, q_like, q_like, q_like
      )
    end

    gigs = scope.order(date: :asc, start_time: :asc).limit(30).to_a
    if only_unstaffed
      gigs = gigs.select { |g| g.staff_assignments.empty? }
    end

    if gigs.any?
      lines = gigs.map do |g|
        day_name = g.date ? dias_es[g.date.wday] : ''
        time_str = g.start_time ? g.start_time.strftime('%I:%M %p') : 'Hora por confirmar'
        staff_names = g.staff_assignments.map { |sa| "#{sa.user&.display_name} ($#{sprintf('%.2f', sa.agreed_amount.to_f)})" }.compact
        staff_summary = staff_names.any? ? staff_names.join(', ') : '⚠️ SIN PERSONAL ASIGNADO'
        "• ID #{g.id}: #{g.date&.strftime('%d/%m/%Y')} (#{day_name}) #{time_str} — Cliente: #{g.client_display_name} | Lugar: #{g.location.presence || 'Por definir'} | Total: $#{sprintf('%.2f', g.amount.to_f)} | Restante: $#{sprintf('%.2f', g.remaining_amount.to_f)} | Personal: #{staff_summary}"
      end

      ui_cards = gigs.first(4).map do |g|
        {
          title: "#{g.client_display_name} — #{g.date&.strftime('%d/%m/%Y')}",
          value: "$#{sprintf('%.2f', g.amount.to_f)} USD",
          subtitle: "#{g.location.presence || 'Ubicación TBD'} • #{g.staff_assignments.any? ? "#{g.staff_assignments.size} asignados" : 'Sin personal asignado'}",
          status: g.staff_assignments.any? ? 'good' : 'warning',
          action_url: "/gigs/#{g.id}"
        }
      end

      {
        success: true,
        count: gigs.size,
        message: "Se encontraron #{gigs.size} evento(s) en la agenda:\n#{lines.join("\n")}",
        ui_cards: ui_cards
      }
    else
      # Buscar eventos cercanos (+/- 4 días) si buscaba una fecha específica
      nearby_msg = ""
      ref_date = exact_date || (day_of_month.present? ? (Date.new(year_num || today.year, month_num || today.month, [day_of_month, Time.days_in_month(month_num || today.month, year_num || today.year)].min) rescue nil) : nil)
      if ref_date.present?
        nearby = company.gigs.where(date: (ref_date - 4.days)..(ref_date + 4.days)).order(date: :asc).includes(:client).limit(5)
        if nearby.any?
          nearby_str = nearby.map { |g| "#{g.client_display_name} (#{g.date&.strftime('%d/%m/%Y')})" }.join(', ')
          nearby_msg = " Eventos cercanos en fechas próximas: #{nearby_str}."
        end
      end

      {
        success: true,
        count: 0,
        message: "No hay eventos anotados para ese criterio en la agenda (fecha libre).#{nearby_msg}"
      }
    end
  end

  def tool_assign_staff_or_combo_to_gig(args)
    gig = if args['gig_id'].present?
            company.gigs.find_by(id: args['gig_id'])
          elsif args['gig_date'].present?
            d = parse_date(args['gig_date'])
            d ? company.gigs.where(date: d).first : nil
          elsif args['gig_query'].present?
            find_gig_by_search(args['gig_query'])
          end

    unless gig
      return { success: false, message: "No encontré el evento o show especificado. Indícame la fecha exacta o el nombre del cliente." }
    end

    assigned_names = []

    ActiveRecord::Base.transaction do
      if args['combo_name'].present?
        q_combo = args['combo_name'].to_s.strip.downcase
        combo = company.staff_combos.includes(staff_combo_members: :user).where('LOWER(name) LIKE ?', "%#{q_combo}%").first
        unless combo
          return { success: false, message: "No encontré ningún Combo de Banda guardado llamado '#{args['combo_name']}'." }
        end

        combo.staff_combo_members.each do |m|
          next unless m.user
          assignment = gig.staff_assignments.find_or_initialize_by(user_id: m.user_id)
          assignment.agreed_amount = m.agreed_amount.to_f
          assignment.save!
          assigned_names << "#{m.user.display_name} ($#{sprintf('%.2f', m.agreed_amount.to_f)})"
        end
      end

      if args['staff_members'].is_a?(Array)
        args['staff_members'].each do |sm|
          worker = find_worker_by_search(sm['name'])
          next unless worker
          agreed = sm['agreed_amount'].to_f
          assignment = gig.staff_assignments.find_or_initialize_by(user_id: worker.id)
          assignment.agreed_amount = agreed
          assignment.save!
          assigned_names << "#{worker.display_name} ($#{sprintf('%.2f', agreed)})"
        end
      end
    end

    if assigned_names.any?
      {
        success: true,
        message: "Listo, asigné al show de #{gig.client_display_name} (#{gig.date&.strftime('%d/%m/%Y')}) a: #{assigned_names.join(', ')}.",
        ui_card: {
          title: "Personal Asignado — #{gig.client_display_name}",
          value: "#{gig.staff_assignments.count} en nómina",
          subtitle: assigned_names.join(', '),
          status: 'good',
          action_url: "/gigs/#{gig.id}"
        }
      }
    else
      { success: false, message: "No se especificó ningún combo ni trabajador válido para asignar." }
    end
  end

  # ==========================================
  # HELPERS
  # ==========================================

  def calculate_current_cash_balance
    total_gigs_received = GigPayment.joins(:gig).where(gigs: { company_id: company.id }).approved.sum(:amount).to_f
    total_cash_deposits = company.cash_adjustments.inflows.sum(:amount).to_f
    total_inflow = total_gigs_received + total_cash_deposits

    total_payroll_paid = company.employee_payments.approved.where.not(funding_source: 'external_capital').sum(:amount).to_f
    total_maintenance = MaintenanceRecord.joins(:item).where(items: { company_id: company.id }).sum(:cost).to_f
    total_investments = company.investments.sum(:amount).to_f
    total_cash_withdrawals = company.cash_adjustments.outflows.sum(:amount).to_f
    total_outflow = total_payroll_paid + total_maintenance + total_investments + total_cash_withdrawals

    (total_inflow - total_outflow).round(2)
  end

  def find_or_create_client(name, phone, email)
    clean_name = name.to_s.strip
    clean_name = "Cliente por Definir" if clean_name.blank?
    client = company.clients.where('LOWER(name) = ?', clean_name.downcase).first

    client ||= company.clients.create!(
      name: clean_name,
      phone: phone.presence || "0000000000",
      email: email.presence || "#{clean_name.parameterize.presence || 'cliente'}-#{SecureRandom.hex(4)}@temp.gigmanager.local",
      priority: 2
    )
    client
  end

  def find_or_create_worker(name)
    clean_name = name.to_s.strip
    return nil if clean_name.blank?

    worker = company.users.workers.where('LOWER(name) = ? OR LOWER(email) LIKE ?', clean_name.downcase, "#{clean_name.downcase}%").first
    worker ||= User.create_eventual_worker!(company: company, name: clean_name, role: 'musician')
    worker
  end

  def find_worker_by_search(query)
    clean = query.to_s.strip.downcase
    return nil if clean.blank?
    company.users.workers.where('LOWER(name) LIKE ? OR LOWER(email) LIKE ?', "%#{clean}%", "%#{clean}%").first ||
      find_or_create_worker(query)
  end

  def find_gig_by_search(query)
    clean = query.to_s.strip.downcase
    return nil if clean.blank?

    # Buscar por id directo
    if clean.match?(/^\d+$/)
      return company.gigs.find_by(id: clean.to_i)
    end

    # Buscar por cliente en shows activos o recientes
    company.gigs.joins(:client)
           .where('LOWER(clients.name) LIKE ?', "%#{clean}%")
           .order(date: :desc)
           .first ||
      company.gigs.where('LOWER(client_email) LIKE ?', "%#{clean}%").order(date: :desc).first
  end

  def parse_date(date_str)
    return nil if date_str.blank?
    Date.parse(date_str.to_s) rescue nil
  end

  def unconfigured_fallback_response(user_message)
    # Si la clave no está configurada, podemos seguir ofreciendo el diagnóstico de la caja localmente!
    diagnostic = run_diagnostic
    alerts_text = diagnostic[:diagnostic_items].map { |i| "• *#{i[:title]}*: #{i[:description]}" }.join("\n")

    {
      reply: "👋 ¡Hola! Soy **Gig IA Copilot**.\n\n" \
             "💰 **Saldo actual en Caja:** $#{sprintf('%.2f', diagnostic[:cash_balance])} USD\n\n" \
             "🔍 **Diagnóstico de tu Empresa:**\n#{alerts_text.presence || '✅ ¡Todo se encuentra al día!'}\n\n" \
             "💡 *Nota:* Para habilitar el procesamiento por voz y comandos inteligentes completos en lenguaje natural con Google Gemini, agrega tu clave gratuita `GEMINI_API_KEY` en tus variables de entorno o credenciales.",
      actions_taken: [],
      cards: []
    }
  end
end
