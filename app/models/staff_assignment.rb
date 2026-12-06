class StaffAssignment < ApplicationRecord
  belongs_to :user
  belongs_to :gig

  validates :agreed_amount, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true

  # Monto pagado directo registrado para este show específico
  def direct_paid
    return 0.0 unless gig.present? && user.present?
    gig.employee_payments.approved.where(user_id: user_id).sum(:amount).to_f
  end

  # Crédito general / pagos desde nómina aplicados en orden cronológico a shows pasados
  def general_credit_applied
    return @general_credit_applied if defined?(@general_credit_applied)
    return @general_credit_applied = 0.0 unless gig.present? && user.present?
    return @general_credit_applied = 0.0 if gig.has_not_occurred?

    comp = gig.company
    w_payments = comp ? comp.employee_payments.approved.where(user_id: user_id).to_a : user.employee_payments.approved.to_a
    w_assignments = comp ? user.staff_assignments.joins(:gig).where(gigs: { company_id: comp.id }).includes(:gig).to_a : user.staff_assignments.includes(:gig).to_a

    service = WorkerBalanceService.new(
      worker: user,
      worker_payments: w_payments,
      worker_assignments: w_assignments
    )
    @general_credit_applied = service.credit_applied_for_gig(gig_id)
  end

  # Total pagado (directo al show + cubierto vía pagos generales de nómina)
  def total_paid
    (direct_paid + general_credit_applied).round(2)
  end

  # Saldo neto de este show (Acordado - Total pagado)
  def balance
    (agreed_amount.to_f - total_paid).round(2)
  end

  # Saldo pendiente de cobro de este show (> 0)
  def pending_balance
    [balance, 0.0].max
  end

  # Saldo a favor de la empresa si se le pagó de más en este show
  def worker_owes_company
    diff = total_paid - agreed_amount.to_f
    diff.positive? ? diff.round(2) : 0.0
  end

  def clear_cached_breakdown!
    # No-op para compatibilidad
  end
end
