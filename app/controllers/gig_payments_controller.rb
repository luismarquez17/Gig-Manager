# frozen_string_literal: true

class GigPaymentsController < ApplicationController
  before_action :require_leader!, except: [:receipt]
  before_action -> { require_module!(:gigs) }, except: [:receipt]
  before_action :set_gig, if: -> { params[:gig_id].present? }
  before_action :set_payment, only: [:edit, :update, :destroy, :receipt, :approve, :reject, :void]

  def index
    if defined?(@gig) && @gig.present?
      @payments = @gig.gig_payments.order(date_paid: :desc)
      @payment_status = @gig.payment_status
      @remaining_amount = @gig.remaining_amount
    else
      @payments = GigPayment.without_receipt_image.joins(:gig).where(gigs: { company_id: current_company.id }).includes(gig: :client).order(date_paid: :desc)
      received_by_gig = GigPayment.joins(:gig).where(gigs: { company_id: current_company.id }).approved.group(:gig_id).sum(:amount)
      all_company_gigs = current_company.gigs.includes(:client).to_a

      @unpaid_gigs = []
      @payment_status_counts = { paid: 0, partial: 0, unpaid: 0 }
      all_company_gigs.each do |gig|
        paid_amt = (received_by_gig[gig.id] || 0).to_f
        if paid_amt < gig.amount.to_f
          @unpaid_gigs << gig
        end
        status = if paid_amt.zero?
                   :unpaid
                 elsif (gig.amount.to_f - paid_amt).positive?
                   :partial
                 else
                   :paid
                 end
        @payment_status_counts[status] += 1
      end

      if @unpaid_gigs.any?
        ActiveRecord::Associations::Preloader.new(
          records: @unpaid_gigs,
          associations: :gig_payments,
          scope: GigPayment.without_receipt_image
        ).call
      end
    end
  end

  def new
    @payment = @gig.gig_payments.new(
      date_paid: Date.today,
      currency: @gig.currency.presence || 'USD',
      payment_method: 'cash'
    )
  end

  def create
    @payment = @gig.gig_payments.new(payment_params)
    @payment.audit_reason = params.dig(:gig_payment, :audit_reason).presence || "Registro de abono inicial"

    if @payment.save
      redirect_to gig_path(@gig), notice: "✅ Pago registrado con éxito. Folio generado: #{@payment.receipt_display_number}."
    else
      render :new, status: :unprocessable_entity
    end
  rescue ActiveRecord::RecordNotFound => e
    Rails.logger.error "[GigPaymentsController#create] RecordNotFound: #{e.message}"
    redirect_to gig_payments_path, alert: "No se encontró el show para registrar el pago."
  rescue StandardError => e
    Rails.logger.error "[GigPaymentsController#create] Exception: #{e.class} - #{e.message}\n#{e.backtrace[0..5].join("\n")}" 
    redirect_to gig_payments_path, alert: "Ocurrió un error al registrar el pago."
  end

  def create_split
    @gig = current_company.gigs.find(params[:gig_id])
    split_payments = params[:split_payments] || []
    
    created_count = 0
    total_split_amount = 0.0

    ActiveRecord::Base.transaction do
      split_payments.each do |sp|
        amt = sp[:amount].to_s.tr(',', '.').strip.to_f
        next if amt <= 0

        p_method = sp[:payment_method].presence || 'cash'
        p_ref = sp[:reference_number].presence
        p_notes = sp[:notes].presence || "Parte de abono dividido / mixto"

        @gig.gig_payments.create!(
          amount: amt,
          currency: @gig.currency.presence || 'USD',
          date_paid: params[:date_paid].presence || Date.today,
          payment_method: p_method,
          reference_number: p_ref,
          notes: p_notes,
          status: 'approved',
          audit_reason: "Abono mixto: $#{amt} vía #{p_method}"
        )
        created_count += 1
        total_split_amount += amt
      end
    end

    if created_count > 0
      redirect_to gig_path(@gig), notice: "✅ Se registraron #{created_count} pagos con éxito por un total de $#{sprintf('%.2f', total_split_amount)} USD."
    else
      redirect_to new_gig_gig_payment_path(@gig), alert: "Debes ingresar al menos un método con monto válido."
    end
  rescue ActiveRecord::RecordInvalid => e
    redirect_to new_gig_gig_payment_path(@gig), alert: "Error al registrar abono dividido: #{e.message}"
  rescue StandardError => e
    redirect_to new_gig_gig_payment_path(@gig), alert: "Ocurrió un error inesperado: #{e.message}"
  end

  def edit
  end

  def update
    @payment.audit_reason = params.dig(:gig_payment, :audit_reason).presence || "Modificación de pago"
    if @payment.update(payment_params)
      redirect_to gig_path(@payment.gig), notice: "✅ Pago actualizado correctamente."
    else
      render :edit, status: :unprocessable_entity
    end
  end

  def destroy
    gig = @payment.gig
    @payment.audit_reason = params[:audit_reason].presence || "Eliminación de pago por el usuario"
    @payment.destroy
    redirect_to gig_path(gig), notice: "🗑️ Pago eliminado correctamente del sistema y registrado en auditoría."
  end

  def void
    reason = params[:void_reason].presence || params[:reason].presence || "Anulación contable solicitada por el usuario"
    @payment.void!(reason, current_user)
    redirect_back fallback_location: gig_path(@payment.gig), notice: "🚫 Abono ##{@payment.receipt_display_number} anulado exitosamente."
  rescue StandardError => e
    redirect_back fallback_location: gig_path(@payment.gig), alert: "Error al anular: #{e.message}"
  end

  def receipt
    @gig = @payment.gig
    @company = @gig.company || current_company
    @client = @gig.client
    render layout: false
  end

  def approve
    @payment.audit_reason = params[:audit_reason].presence || "Aprobación de abono reportado por el cliente por el Líder #{current_user.display_name}"
    @payment.approved_at = Time.current
    @payment.approved_by = current_user
    @payment.status = 'approved'

    if @payment.save
      redirect_back fallback_location: gig_path(@payment.gig), notice: "✅ Abono aprobado exitosamente. Folio asignado: #{@payment.receipt_display_number}."
    else
      redirect_back fallback_location: gig_path(@payment.gig), alert: "Error al aprobar: #{@payment.errors.full_messages.join(', ')}"
    end
  end

  def reject
    @payment.audit_reason = "Rechazo de abono de cliente: #{params[:rejection_reason]}"
    @payment.status = 'rejected'
    @payment.rejection_reason = params[:rejection_reason].presence || "Comprobante no válido o no reflejado en cuenta."

    if @payment.save
      redirect_back fallback_location: gig_path(@payment.gig), notice: "❌ Abono rechazado correctamente."
    else
      redirect_back fallback_location: gig_path(@payment.gig), alert: "Error al rechazar: #{@payment.errors.full_messages.join(', ')}"
    end
  end

  private

  def set_gig
    @gig = current_company.gigs.includes(:client).find(params[:gig_id])
  end

  def set_payment
    if current_user&.client?
      @payment = GigPayment.joins(:gig).where(gigs: { client_id: current_user.client_id }).find(params[:id])
    else
      @payment = GigPayment.joins(:gig).where(gigs: { company_id: current_company.id }).find(params[:id])
    end
  end

  def payment_params
    params.require(:gig_payment).permit(
      :amount, :currency, :date_paid, :is_advance, :payer_name,
      :for_date, :category, :notes, :payment_method, :receipt_number, :audit_reason
    )
  end
end
