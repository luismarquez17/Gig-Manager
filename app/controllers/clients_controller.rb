class ClientsController < ApplicationController
  before_action :require_leader!
  before_action -> { require_module!(:clients_crm) }

  def index
    @clients = current_company.clients.includes(:gigs)

    # Métricas globales de deuda únicamente sobre eventos que ya pasaron (date < hoy)
    past_gig_amounts = current_company.gigs
                                      .where('gigs.date IS NOT NULL AND gigs.date < ?', Date.current)
                                      .pluck(:id, :client_id, :amount)
    past_paid_by_gig = past_gig_amounts.any? ? GigPayment.approved.where(gig_id: past_gig_amounts.map(&:first)).group(:gig_id).sum(:amount) : {}

    @total_debt_global = 0.0
    debtor_ids = {}
    past_gig_amounts.each do |gid, cid, amt|
      rem = amt.to_f - past_paid_by_gig[gid].to_f
      if rem > 0.01
        @total_debt_global += rem
        debtor_ids[cid] = true if cid.present?
      end
    end
    @total_debt_global = @total_debt_global.round(2)
    @debtors_count = debtor_ids.size

    if params[:query].present?
      terms = params[:query].split(/\s+/)
      terms.each do |term|
        next if term.blank?
        query_term = "%#{term}%"
        @clients = @clients.where("unaccent(name) ILIKE unaccent(?) OR phone ILIKE ?", query_term, query_term)
      end
    end

    if params[:priority].present?
      @clients = @clients.where(priority: params[:priority].downcase)
    end

    if params[:has_debt] == "true"
      @clients = @clients.to_a
      preload_lightweight_payments_for_clients(@clients)
      @clients = @clients.select(&:has_debt?)
    end

    if params[:sort] == "deuda_desc"
      @clients = @clients.to_a
      preload_lightweight_payments_for_clients(@clients)
      @clients = @clients.sort_by { |c| -c.total_debt }
    elsif params[:sort] == "presupuesto_desc" || params[:sort] == "presupuesto_asc"
      direction = params[:sort] == "presupuesto_desc" ? "DESC" : "ASC"
      if @clients.is_a?(Array)
        @clients = @clients.sort_by { |c| (direction == "DESC" ? -1 : 1) * c.gigs.sum { |g| g.amount.to_f } }
      else
        @clients = @clients.left_joins(:gigs)
                           .group("clients.id")
                           .order(Arel.sql("COALESCE(SUM(gigs.amount), 0) #{direction}")).to_a
        preload_lightweight_payments_for_clients(@clients)
      end
    elsif params[:sort] == "antiguedad_asc"
      if @clients.is_a?(Array)
        @clients = @clients.sort_by { |c| c.created_at.to_i }
      else
        @clients = @clients.order(created_at: :asc).to_a
        preload_lightweight_payments_for_clients(@clients)
      end
    else
      if @clients.is_a?(Array)
        @clients = @clients.sort_by { |c| -c.created_at.to_i }
      else
        @clients = @clients.order(created_at: :desc).to_a
        preload_lightweight_payments_for_clients(@clients)
      end
    end
  end

  def debts
    all_clients = current_company.clients.includes(:gigs).to_a
    preload_lightweight_payments_for_clients(all_clients)

    # Solo eventos cuya fecha ya pasó y tienen saldo pendiente (nunca eventos futuros)
    unpaid_gigs_scope = current_company.gigs
                                       .includes(:client)
                                       .where('gigs.date IS NOT NULL AND gigs.date < ?', Date.current)
                                       .where(
                                         'gigs.amount > COALESCE((SELECT SUM(gp.amount) FROM gig_payments gp WHERE gp.gig_id = gigs.id), 0)'
                                       ).to_a
    if unpaid_gigs_scope.any?
      ActiveRecord::Associations::Preloader.new(
        records: unpaid_gigs_scope,
        associations: :gig_payments,
        scope: GigPayment.without_receipt_image
      ).call
    end

    @expired_unpaid_gigs       = unpaid_gigs_scope.to_a.select { |g| g.remaining_amount.to_f > 0 }
    @total_debt_global         = @expired_unpaid_gigs.sum { |g| g.remaining_amount.to_f }
    @expired_debt_total        = @total_debt_global
    @total_unpaid_gigs_count   = @expired_unpaid_gigs.size
    @expired_unpaid_gigs_count = @expired_unpaid_gigs.size
    @total_debtors_count       = all_clients.count(&:has_debt?)

    @clients_with_debt = all_clients.select(&:has_debt?)

    if params[:query].present?
      query_term = params[:query].downcase.strip
      @clients_with_debt = @clients_with_debt.select do |c|
        c.name.to_s.downcase.include?(query_term) ||
        c.phone.to_s.downcase.include?(query_term) ||
        c.email.to_s.downcase.include?(query_term)
      end
    end

    @clients_with_debt = @clients_with_debt.sort_by { |c| -c.total_debt }

    @pending_payments_by_client = GigPayment.joins(:gig)
                                            .where(gigs: { company_id: current_company.id })
                                            .pending_approval
                                            .group('gigs.client_id')
                                            .sum(:amount)
  end

  def new
    @client = current_company.clients.build
  end

  def show
    @client = current_company.clients.find(params[:id])
    @ultimo_gig = @client.gigs.order(date: :desc).first
  end

  def debt
    @client = current_company.clients.find(params[:id])
    @unpaid_gigs = @client.sorted_unpaid_gigs
    @total_debt = @client.total_debt
    @all_gigs = @client.gigs.includes(:gig_payments).order(date: :desc, id: :desc)
    @recent_payments = GigPayment.joins(:gig)
                                 .where(gigs: { client_id: @client.id, company_id: current_company.id })
                                 .approved
                                 .order(date_paid: :desc, created_at: :desc)
                                 .limit(10)
    @pending_approval_payments = GigPayment.joins(:gig)
                                           .where(gigs: { client_id: @client.id, company_id: current_company.id })
                                           .pending_approval
                                           .includes(:gig)
                                           .order(created_at: :desc)
    @gig_audit_logs_by_gig_id = FinancialAuditLog.where(
      company_id: current_company.id,
      auditable_type: 'Gig',
      auditable_id: @unpaid_gigs.map(&:id)
    ).recent_first.group_by(&:auditable_id)
    @client_balance_logs = FinancialAuditLog.where(
      company_id: current_company.id,
      auditable_type: 'Client',
      auditable_id: @client.id
    ).recent_first.limit(15)
    @future_unpaid_gigs = @all_gigs.select { |g| (g.date.blank? || g.date >= Date.today) && g.remaining_amount.to_f > 0 }
    @rate_info = (current_company&.exchange_rate_details rescue nil) || (ExchangeRateService.today_rate_info rescue nil)
  end

  def reconcile_account
    @client = current_company.clients.find(params[:id])
    selected_gig = params[:gig_id].present? ? @client.gigs.find_by(id: params[:gig_id]) : nil
    real_debt_raw = params[:real_debt_amount].to_s.tr(',', '.').strip
    reason = params[:reason].to_s.strip.presence || "Ajuste manual de saldo en Deudores"
    reference_number = params[:reference_number].presence

    if real_debt_raw.blank?
      redirect_to debt_client_path(@client), alert: "⚠️ Debes ingresar el monto que debe el cliente."
      return
    end

    target_real_debt = real_debt_raw.to_f.round(2)
    if target_real_debt < 0
      redirect_to debt_client_path(@client), alert: "⚠️ El monto no puede ser negativo."
      return
    end

    current_app_debt = @client.total_debt.round(2)
    diff = (target_real_debt - current_app_debt).round(2)

    if diff.abs < 0.01
      redirect_to debt_client_path(@client), notice: "ℹ️ El saldo de la app ($#{sprintf('%.2f', current_app_debt)}) ya coincide exactamente con $#{sprintf('%.2f', target_real_debt)}."
      return
    end

    timestamp = Time.current.strftime("%d/%m/%Y %I:%M %p")
    ref_str = reference_number.present? ? " | Ref/Soporte: #{reference_number}" : ""

    if diff > 0
      ActiveRecord::Base.transaction do
        # Solo eventos pasados cuentan en total_debt; si el seleccionado es futuro o nil, usamos el último pasado o creamos uno de ajuste
        target_gig = if selected_gig.present? && selected_gig.date.present? && selected_gig.date < Date.today
                       selected_gig
                     else
                       @client.gigs.where('date IS NOT NULL AND date < ?', Date.today).order(date: :desc, id: :desc).first
                     end

        if target_gig.nil?
          target_gig = @client.gigs.create!(
            company: current_company,
            date: Date.yesterday,
            location: "Saldo acumulado / Ajuste manual",
            amount: 0.0,
            currency: 'USD',
            details: "• Creado automáticamente por ajuste de saldo en Deudores (#{timestamp} por #{current_user.display_name})"
          )
        end

        old_amount = target_gig.amount.to_f.round(2)
        new_amount = (old_amount + diff).round(2)
        note = "Ajuste de Saldo (#{timestamp} por #{current_user.display_name}): De $#{sprintf('%.2f', current_app_debt)} a $#{sprintf('%.2f', target_real_debt)} [+$#{sprintf('%.2f', diff)}] — #{reason}#{ref_str}"

        target_gig.amount = new_amount
        target_gig.details = target_gig.details.present? ? "#{target_gig.details}\n• #{note}" : "• #{note}"
        target_gig.save!

        FinancialAuditLog.create!(
          company: current_company,
          user: current_user,
          action: 'updated',
          auditable_type: 'Client',
          auditable_id: @client.id,
          amount_before: current_app_debt,
          amount_after: target_real_debt,
          currency: target_gig.currency.presence || 'USD',
          reason: "#{reason}#{ref_str}",
          details: {
            source: 'client_account_reconciliation',
            app_debt_before: current_app_debt,
            target_real_debt: target_real_debt,
            old_gig_amount: old_amount,
            new_gig_amount: new_amount,
            diff: diff,
            gig_id: target_gig.id,
            reference_number: reference_number,
            client_id: @client.id,
            client_name: @client.name
          },
          ip_address: request.remote_ip
        )
      end

      redirect_to debt_client_path(@client), notice: "✅ Saldo actualizado de $#{sprintf('%.2f', current_app_debt)} a $#{sprintf('%.2f', target_real_debt)} USD."
    else
      # diff < 0: distribuir automáticamente la reducción en el show elegido y/o en cascada sin límites
      remaining_to_reduce = diff.abs.round(2)
      ordered_gigs = @client.sorted_unpaid_gigs.dup
      if selected_gig.present? && ordered_gigs.delete(selected_gig)
        ordered_gigs.unshift(selected_gig)
      end

      ActiveRecord::Base.transaction do
        if params[:negative_mode] == 'adjust_agreed'
          ordered_gigs.each do |g|
            break if remaining_to_reduce <= 0.009
            pending_g = g.remaining_amount.to_f.round(2)
            next if pending_g <= 0.009

            cut = [remaining_to_reduce, pending_g].min.round(2)
            old_amt = g.amount.to_f.round(2)
            new_amt = [old_amt - cut, 0.0].max.round(2)
            note = "Ajuste de Saldo (#{timestamp} por #{current_user.display_name}): -$#{sprintf('%.2f', cut)} — #{reason}#{ref_str}"

            g.amount = new_amt
            g.details = g.details.present? ? "#{g.details}\n• #{note}" : "• #{note}"
            g.save!

            FinancialAuditLog.create!(
              company: current_company,
              user: current_user,
              action: 'updated',
              auditable_type: 'Gig',
              auditable_id: g.id,
              amount_before: old_amt,
              amount_after: new_amt,
              currency: g.currency.presence || 'USD',
              reason: "#{reason}#{ref_str}",
              details: {
                source: 'client_account_reconciliation',
                app_debt_before: current_app_debt,
                target_real_debt: target_real_debt,
                old_gig_amount: old_amt,
                new_gig_amount: new_amt,
                diff: -cut,
                client_id: @client.id,
                client_name: @client.name
              },
              ip_address: request.remote_ip
            )
            remaining_to_reduce = (remaining_to_reduce - cut).round(2)
          end
        else
          payment_method = params[:payment_method].presence || 'cash'
          date_paid = params[:date_paid].present? ? (Date.parse(params[:date_paid]) rescue Date.today) : Date.today

          ordered_gigs.each do |g|
            break if remaining_to_reduce <= 0.009
            pending_g = g.remaining_amount.to_f.round(2)
            next if pending_g <= 0.009

            allocation = [remaining_to_reduce, pending_g].min.round(2)
            payment = g.gig_payments.new(
              amount: allocation,
              currency: g.currency.presence || 'USD',
              date_paid: date_paid,
              payment_method: payment_method,
              reference_number: reference_number,
              notes: "[Ajuste de Deudores] #{reason}",
              status: 'approved',
              approved_at: Time.current,
              approved_by: current_user,
              audit_reason: "Ajuste de Deudores (#{current_user.display_name}): Saldo real $#{sprintf('%.2f', target_real_debt)} vs App $#{sprintf('%.2f', current_app_debt)} — #{reason}"
            )
            payment.receipt_image = params[:receipt_image] if params[:receipt_image].present? && remaining_to_reduce == diff.abs.round(2)
            payment.save!

            remaining_to_reduce = (remaining_to_reduce - allocation).round(2)
          end
        end

        FinancialAuditLog.create!(
          company: current_company,
          user: current_user,
          action: 'updated',
          auditable_type: 'Client',
          auditable_id: @client.id,
          amount_before: current_app_debt,
          amount_after: target_real_debt,
          currency: 'USD',
          reason: "#{reason}#{ref_str}",
          details: {
            source: 'client_account_reconciliation',
            app_debt_before: current_app_debt,
            target_real_debt: target_real_debt,
            diff: diff,
            mode: params[:negative_mode].presence || 'payment',
            payment_method: params[:payment_method].presence,
            reference_number: reference_number,
            client_id: @client.id,
            client_name: @client.name
          },
          ip_address: request.remote_ip
        )
      end

      redirect_to debt_client_path(@client), notice: "✅ Saldo actualizado de $#{sprintf('%.2f', current_app_debt)} a $#{sprintf('%.2f', target_real_debt)} USD."
    end
  rescue StandardError => e
    Rails.logger.error("[ClientsController#reconcile_account] Error: #{e.message}")
    redirect_to debt_client_path(@client), alert: "⚠️ No se pudo actualizar el saldo: #{e.message}"
  end

  def reconcile_gig
    @client = current_company.clients.find(params[:id])
    gig = @client.gigs.find(params[:gig_id])
    reconcile_type = params[:reconcile_type].to_s
    reason = params[:reason].to_s.strip
    reference_number = params[:reference_number].presence

    if reason.length < 4
      redirect_to debt_client_path(@client), alert: "⚠️ Debes indicar un motivo claro (mínimo 4 caracteres) para dejar respaldo en la auditoría."
      return
    end

    if reconcile_type == 'adjust_agreed'
      new_amount_raw = params[:new_amount].to_s.tr(',', '.').strip
      if new_amount_raw.blank?
        redirect_to debt_client_path(@client), alert: "⚠️ Debes ingresar el nuevo monto acordado para el show."
        return
      end

      new_amount = new_amount_raw.to_f.round(2)
      if new_amount < 0
        redirect_to debt_client_path(@client), alert: "⚠️ El monto acordado no puede ser negativo."
        return
      end

      old_amount = gig.amount.to_f.round(2)
      if (new_amount - old_amount).abs < 0.01
        redirect_to debt_client_path(@client), alert: "ℹ️ El monto ingresado es igual al monto actual del show."
        return
      end

      ActiveRecord::Base.transaction do
        timestamp = Time.current.strftime("%d/%m/%Y %I:%M %p")
        diff = new_amount - old_amount
        diff_str = "#{diff >= 0 ? '+$' : '-$'}#{sprintf('%.2f', diff.abs)}"
        ref_str = reference_number.present? ? " | Ref/Soporte: #{reference_number}" : ""
        note = "Cuadre en Deudores (#{timestamp} por #{current_user.display_name}): De $#{sprintf('%.2f', old_amount)} a $#{sprintf('%.2f', new_amount)} [#{diff_str}] — Motivo: #{reason}#{ref_str}"

        gig.amount = new_amount
        gig.details = gig.details.present? ? "#{gig.details}\n• #{note}" : "• #{note}"
        gig.save!

        FinancialAuditLog.create!(
          company: current_company,
          user: current_user,
          action: 'updated',
          auditable_type: 'Gig',
          auditable_id: gig.id,
          amount: new_amount,
          reason: "#{reason}#{ref_str}",
          metadata: {
            source: 'debtors_reconciliation',
            old_amount: old_amount,
            new_amount: new_amount,
            diff: diff.round(2),
            client_id: @client.id,
            client_name: @client.name
          }
        )
      end

      redirect_to debt_client_path(@client), notice: "⚖️ Cuadre aplicado al show del #{gig.date&.strftime('%d/%m/%Y') || "##{gig.id}"}: Monto acordado actualizado a $#{sprintf('%.2f', new_amount)} USD (registrado en Auditoría)."
    elsif reconcile_type == 'record_adjustment_payment'
      adj_amount = params[:payment_amount].to_s.tr(',', '.').strip.to_f.round(2)
      pending_now = gig.remaining_amount.to_f.round(2)

      if adj_amount <= 0
        redirect_to debt_client_path(@client), alert: "⚠️ El monto del abono/descuento debe ser mayor a $0.00."
        return
      end

      if adj_amount > (pending_now + 0.01)
        redirect_to debt_client_path(@client), alert: "⚠️ El monto ($#{sprintf('%.2f', adj_amount)}) supera el saldo pendiente de ese show ($#{sprintf('%.2f', pending_now)})."
        return
      end

      payment_method = params[:payment_method].presence || 'cash'
      date_paid = params[:date_paid].present? ? (Date.parse(params[:date_paid]) rescue Date.today) : Date.today
      receipt_image = params[:receipt_image]

      payment = gig.gig_payments.new(
        amount: adj_amount,
        currency: gig.currency.presence || 'USD',
        date_paid: date_paid,
        payment_method: payment_method,
        reference_number: reference_number,
        notes: "[Cuadre en Deudores] #{reason}",
        status: 'approved',
        approved_at: Time.current,
        approved_by: current_user,
        audit_reason: "Cuadre individual de show por #{current_user.display_name}: #{reason}"
      )
      payment.receipt_image = receipt_image if receipt_image.present?
      payment.save!

      redirect_to debt_client_path(@client), notice: "✅ Cuadre registrado en el show del #{gig.date&.strftime('%d/%m/%Y') || "##{gig.id}"}: Abono de $#{sprintf('%.2f', adj_amount)} USD (Folio #{payment.receipt_display_number})."
    else
      redirect_to debt_client_path(@client), alert: "⚠️ Tipo de cuadre no reconocido."
    end
  rescue StandardError => e
    Rails.logger.error("[ClientsController#reconcile_gig] Error: #{e.message}")
    redirect_to debt_client_path(@client), alert: "⚠️ No se pudo aplicar el cuadre: #{e.message}"
  end

  def record_debt_payment
    @client = current_company.clients.find(params[:id])
    amount = params[:amount].to_s.tr(',', '.').strip.to_f
    payment_method = params[:payment_method].presence || 'cash'
    date_paid = params[:date_paid].present? ? (Date.parse(params[:date_paid]) rescue Date.today) : Date.today
    reference_number = params[:reference_number].presence
    notes = params[:notes].presence
    receipt_image = params[:receipt_image]

    result = @client.apply_debt_payment!(
      amount: amount,
      payment_method: payment_method,
      date_paid: date_paid,
      reference_number: reference_number,
      notes: notes,
      receipt_image: receipt_image,
      user: current_user
    )

    notice_parts = ["✅ ¡Abono de $#{sprintf('%.2f', result[:total_applied])} USD registrado con éxito en la cuenta de #{@client.name}!"]

    if result[:settled_gigs].any?
      settled_names = result[:settled_gigs].map { |g| g.location.presence || g.date&.strftime('%d/%m/%Y') || "##{g.id}" }
      notice_parts << "🎯 Shows 100% saldados (#{result[:settled_gigs].size}): #{settled_names.join(', ')}."
    end

    if result[:partial_gigs].any?
      p_gig = result[:partial_gigs].first
      p_name = p_gig.location.presence || p_gig.date&.strftime('%d/%m/%Y') || "##{p_gig.id}"
      notice_parts << "⏳ Show con saldo parcial: #{p_name} (restante: $#{sprintf('%.2f', p_gig.remaining_amount)} USD)."
    end

    destination = case params[:redirect_to]
                  when 'debts' then debts_clients_path
                  when 'client' then client_path(@client)
                  else debt_client_path(@client)
                  end

    redirect_to destination, notice: notice_parts.join(" ")
  rescue ArgumentError => e
    destination = params[:redirect_to] == 'debts' ? debts_clients_path : (debt_client_path(@client) rescue clients_path)
    redirect_to destination, alert: "⚠️ No se pudo procesar el abono: #{e.message}"
  rescue StandardError => e
    Rails.logger.error "[ClientsController#record_debt_payment] Error: #{e.message}\n#{e.backtrace[0..5].join("\n")}"
    destination = params[:redirect_to] == 'debts' ? debts_clients_path : (debt_client_path(@client) rescue clients_path)
    redirect_to destination, alert: "⚠️ Ocurrió un error inesperado al procesar el abono: #{e.message}"
  end

  def create
    @client = current_company.clients.build(client_params)
    if @client.save
      @client.update_priority! if @client.respond_to?(:update_priority!)
      redirect_to clients_path, notice: "🎯 ¡Cliente registrado con éxito!"
    else
      render :new, status: :unprocessable_entity
    end
  end

  def update
    @client = current_company.clients.find(params[:id])
    if @client.update(client_params)
      @client.update_priority! if @client.respond_to?(:update_priority!)
      redirect_to client_path(@client), notice: "✅ Datos actualizados correctamente."
    else
      @ultimo_gig = @client.gigs.order(date: :desc).first
      render :show, status: :unprocessable_entity
    end
  end

  private

  def preload_lightweight_payments_for_clients(clients_list)
    gigs = clients_list.flat_map(&:gigs)
    return if gigs.empty?
    ActiveRecord::Associations::Preloader.new(
      records: gigs,
      associations: :gig_payments,
      scope: GigPayment.without_receipt_image
    ).call
  end

  def client_params
    params.require(:client).permit(
      :name, :phone, :email, :notes, 
      gigs_attributes: [:id, :amount, :location, :currency, :date]
    )
  end
end