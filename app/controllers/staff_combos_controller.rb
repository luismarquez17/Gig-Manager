# frozen_string_literal: true

class StaffCombosController < ApplicationController
  before_action :require_leader!
  before_action -> { require_module!(:gigs) }

  def index
    combos = current_company.staff_combos.includes(staff_combo_members: :user).order(:name)
    render json: { combos: combos.map(&:as_json_payload) }
  end

  def create
    name = params[:name].to_s.strip
    if name.blank?
      render json: { success: false, error: "Debes ingresar un nombre para el combo de banda." }, status: :unprocessable_entity
      return
    end

    members_param = params[:members]
    members_list = members_param.respond_to?(:values) ? members_param.values : Array(members_param)
    if members_list.blank?
      render json: { success: false, error: "Agrega al menos un trabajador o músico antes de guardar el combo." }, status: :unprocessable_entity
      return
    end

    combo = nil
    ActiveRecord::Base.transaction do
      combo = current_company.staff_combos.create!(name: name)

      seen_user_ids = {}
      members_list.each do |entry|
        user = if entry[:user_id].present?
                 current_company.users.find_by(id: entry[:user_id])
               elsif entry[:eventual_name].present?
                 User.create_eventual_worker!(
                   company: current_company,
                   name: entry[:eventual_name].to_s.strip,
                   role: entry[:eventual_role].presence || 'staff',
                   phone: entry[:eventual_phone].presence
                 )
               end

        next unless user && (user.staff? || user.leader? || user.musician? || user.superadmin?)
        next if seen_user_ids[user.id]

        seen_user_ids[user.id] = true
        agreed_amount = entry[:agreed_amount].to_s.tr(',', '.').to_f
        combo.staff_combo_members.create!(user: user, agreed_amount: agreed_amount)
      end

      raise ActiveRecord::Rollback if combo.staff_combo_members.empty?
    end

    if combo&.persisted? && combo.staff_combo_members.any?
      render json: { success: true, combo: combo.as_json_payload }, status: :created
    else
      render json: { success: false, error: "No se pudieron guardar los integrantes del combo." }, status: :unprocessable_entity
    end
  rescue ActiveRecord::RecordInvalid => e
    render json: { success: false, error: e.record.errors.full_messages.to_sentence }, status: :unprocessable_entity
  end

  def destroy
    combo = current_company.staff_combos.find(params[:id])
    combo.destroy!
    render json: { success: true }
  rescue ActiveRecord::RecordNotFound
    render json: { success: false, error: "Combo no encontrado." }, status: :not_found
  end
end
