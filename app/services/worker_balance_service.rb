# frozen_string_literal: true

class WorkerBalanceService
  attr_reader :worker, :worker_payments, :worker_assignments, :agreed_total, :paid_total, :payment_count, :today

  def initialize(worker:, worker_payments: [], worker_assignments: [], agreed_total: nil, paid_total: nil, payment_count: nil, today: Date.current)
    @worker             = worker
    @worker_payments    = worker_payments || []
    @worker_assignments = worker_assignments || []
    @agreed_total       = (agreed_total || @worker_assignments.sum { |sa| sa.agreed_amount.to_f }).to_f
    @paid_total         = (paid_total || @worker_payments.select(&:approved?).sum { |p| p.amount.to_f }).to_f
    @payment_count      = payment_count || @worker_payments.count(&:approved?)
    @today              = today
  end

  def self.build_metrics_for_company(company)
    workers = company.users.workers.without_avatar_base64.order(:email)
    worker_ids = workers.pluck(:id)

    staff_agreed_sums = StaffAssignment.joins(:gig)
                                       .where(gigs: { company_id: company.id }, user_id: worker_ids)
                                       .group(:user_id)
                                       .sum(:agreed_amount)
    paid_sums         = company.employee_payments.approved.where.not(payment_method: 'Ajuste contable').where(user_id: worker_ids).group(:user_id).sum(:amount)
    counts            = company.employee_payments.approved.where.not(payment_method: 'Ajuste contable').where(user_id: worker_ids).group(:user_id).count

    assignments_by_worker = StaffAssignment
      .joins(:gig)
      .where(gigs: { company_id: company.id }, user_id: worker_ids)
      .includes(gig: :client)
      .group_by(&:user_id)

    all_approved_payments = company.employee_payments.approved.where(user_id: worker_ids).includes(:gig)
    payments_by_worker    = all_approved_payments.group_by(&:user_id)

    today = Date.current

    workers.map do |worker|
      new(
        worker:             worker,
        worker_payments:    payments_by_worker[worker.id] || [],
        worker_assignments: assignments_by_worker[worker.id] || [],
        agreed_total:       staff_agreed_sums[worker.id].to_f,
        paid_total:         paid_sums[worker.id].to_f,
        payment_count:      counts[worker.id] || 0,
        today:              today
      ).to_h
    end
  end

  def to_h
    {
      worker:         worker,
      total_paid:     paid_total,
      agreed_amount:  agreed_total,
      balance:        balance,
      past_balance:   past_balance,
      future_balance: future_balance,
      overpaid:       overpaid,
      payment_count:  payment_count,
      gig_debts:      gig_debts,
      future_gigs:    future_gigs
    }
  end

  def balance
    agreed_total - paid_total
  end

  def paid_by_gig
    @paid_by_gig ||= worker_payments.group_by(&:gig_id).transform_values { |ps| ps.sum { |p| p.amount.to_f } }
  end

  def past_assignments
    @past_assignments ||= worker_assignments
      .select { |sa| sa.gig.present? && sa.gig.date.present? && sa.gig.date <= today }
      .sort_by { |sa| sa.gig.date }
  end

  def future_assignments
    @future_assignments ||= worker_assignments
      .select { |sa| sa.gig.present? && (sa.gig.date.blank? || sa.gig.date > today) }
      .sort_by { |sa| sa.gig.date || today }
  end

  def raw_past_balance
    @raw_past_balance ||= past_assignments.sum do |sa|
      unpaid = sa.agreed_amount.to_f - paid_by_gig[sa.gig_id].to_f
      unpaid.positive? ? unpaid : 0
    end
  end

  def raw_past_overpaid
    @raw_past_overpaid ||= past_assignments.sum do |sa|
      excess = paid_by_gig[sa.gig_id].to_f - sa.agreed_amount.to_f
      excess.positive? ? excess : 0
    end
  end

  def raw_future_overpaid
    @raw_future_overpaid ||= future_assignments.sum do |sa|
      excess = paid_by_gig[sa.gig_id].to_f - sa.agreed_amount.to_f
      excess.positive? ? excess : 0
    end
  end

  def net_adjustment_credits
    @net_adjustment_credits ||= worker_payments
      .select { |p| p.gig_id.nil? }
      .sum { |p| p.amount.to_f - p.expected_amount.to_f }
  end

  def past_balance
    net = raw_past_balance - raw_past_overpaid - net_adjustment_credits
    net >= 0 ? net.round(2) : 0.0
  end

  # Distribuye en orden cronológico (FIFO) los créditos generales (pagos en nómina sin gig_id
  # o excedentes pagados en otros shows) sobre los shows pasados pendientes de pago directo.
  def credit_applied_by_gig
    @credit_applied_by_gig ||= begin
      credits = Hash.new(0.0)
      available_credit = [net_adjustment_credits + raw_past_overpaid + raw_future_overpaid, 0.0].max

      if available_credit.positive?
        past_assignments.each do |sa|
          break if available_credit <= 0

          direct = paid_by_gig[sa.gig_id].to_f
          unpaid = [sa.agreed_amount.to_f - direct, 0.0].max
          next if unpaid <= 0

          applied = [available_credit, unpaid].min.round(2)
          credits[sa.gig_id] = (credits[sa.gig_id] + applied).round(2)
          available_credit = (available_credit - applied).round(2)
        end
      end

      credits
    end
  end

  def credit_applied_for_gig(gig_id)
    return 0.0 if gig_id.blank?
    credit_applied_by_gig[gig_id].to_f
  end

  def gig_debts
    return [] if past_balance <= 0

    @gig_debts ||= begin
      debts = []

      past_assignments.each do |sa|
        paid_for_gig   = (paid_by_gig[sa.gig_id].to_f + credit_applied_for_gig(sa.gig_id)).round(2)
        pending_raw    = (sa.agreed_amount.to_f - paid_for_gig).round(2)
        next if pending_raw <= 0

        debts << {
          gig:            sa.gig,
          agreed_amount:  sa.agreed_amount.to_f,
          paid_amount:    paid_for_gig,
          pending_amount: pending_raw,
          type:           :assignment
        }
      end

      effective_standalone_debt = [-net_adjustment_credits - raw_past_overpaid, 0].max.round(2)
      if effective_standalone_debt > 0
        debts << {
          gig:            nil,
          agreed_amount:  effective_standalone_debt,
          paid_amount:    0.0,
          pending_amount: effective_standalone_debt,
          type:           :adjustment,
          title:          "Ajustes contables del Líder (Deuda pendiente)"
        }
      end

      assigned_gig_ids = worker_assignments.map(&:gig_id)
      standalone_payments = worker_payments.reject { |p| assigned_gig_ids.include?(p.gig_id) }
      standalone_by_gig   = standalone_payments.group_by(&:gig_id)

      standalone_by_gig.each do |_gig_id, ps|
        next if _gig_id.nil?
        gig = ps.first.gig
        next if gig.present? && (gig.date.blank? || gig.date > today)

        paid_for_gig = ps.sum { |p| p.amount.to_f }
        expected     = ps.map { |p| p.expected_amount.to_f }.max || 0.0
        pending      = expected - paid_for_gig
        next if pending <= 0

        debts << {
          gig:            gig,
          agreed_amount:  expected,
          paid_amount:    paid_for_gig,
          pending_amount: pending,
          type:           :standalone
        }
      end

      debts.sort_by { |d| d[:gig]&.date || today }.reverse
    end
  end

  def overpaid
    net = raw_past_overpaid + raw_future_overpaid + net_adjustment_credits - raw_past_balance
    net >= 0 ? net.round(2) : 0.0
  end

  def future_balance
    @future_balance ||= future_assignments.sum do |sa|
      unpaid = sa.agreed_amount.to_f - paid_by_gig[sa.gig_id].to_f
      unpaid.positive? ? unpaid : 0
    end.round(2)
  end

  def future_gigs
    @future_gigs ||= future_assignments.filter_map do |sa|
      paid_for_gig = paid_by_gig[sa.gig_id].to_f
      pending      = sa.agreed_amount.to_f - paid_for_gig
      next if pending <= 0

      {
        gig:            sa.gig,
        agreed_amount:  sa.agreed_amount.to_f,
        paid_amount:    paid_for_gig,
        pending_amount: pending
      }
    end.sort_by { |d| d[:gig]&.date || today }
  end
end
