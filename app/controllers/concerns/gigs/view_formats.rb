# frozen_string_literal: true

module Gigs
  module ViewFormats
    extend ActiveSupport::Concern

    def load_in_checklist
      @gig ||= current_company.gigs.find(params[:id])
      @gig_items = @gig.gig_items.includes(:item).order('items.name ASC')
      render layout: false
    end

    def print_contract
      render layout: false
    end

    def flashcard
      render layout: false
    end
  end
end
