Rails.application.routes.draw do
  # Health check nativo de Rails para Render y monitoreo de uptime
  get "up" => "rails/health#show", as: :rails_health_check

  devise_for :users, controllers: {
    registrations: 'users/registrations',
    omniauth_callbacks: 'users/omniauth_callbacks'
  }
  
  authenticated :user do
    root "pages#dashboard", as: :authenticated_root
  end

  get '/dashboard', to: 'pages#dashboard', as: :dashboard
  root "landing#index"
  get '/landing', to: 'landing#index', as: :public_landing
  get '/terms', to: 'pages#terms', as: :terms
  get '/privacy', to: 'pages#privacy', as: :privacy

  # Superadmin Namespace
  namespace :superadmin do
    get '/', to: 'dashboard#index', as: :dashboard
    resources :companies do
      member do
        patch :toggle_status
        post :regenerate_token
        post :switch_tenant
      end
    end
    resources :subscription_payments, only: [:index] do
      collection do
        get :pending_summary
      end
      member do
        post :approve
        post :reject
      end
    end
    resources :clients, only: [:index]
    post '/switch_tenant', to: 'companies#switch_tenant', as: :switch_tenant_global
  end

  # Link de unión / onboarding de empresas (equipo) y wizard de bienvenida (líderes)
  get '/join/:slug', to: 'onboarding#show', as: :join_company
  post '/join/:slug', to: 'onboarding#process_join', as: :process_join_company

  get '/welcome', to: 'company_onboarding#show', as: :welcome_onboarding
  patch '/welcome', to: 'company_onboarding#update'
  post '/welcome/skip', to: 'company_onboarding#skip', as: :skip_welcome_onboarding
  patch '/tour_progress', to: 'tour_progress#update', as: :tour_progress


  resources :shopping_items do
    member do
      patch :toggle_purchased
      get   :add_to_inventory
      post  :increment_inventory
    end
  end

  resources :reinvestment_goals do
    member do
      post  :deposit
      patch :toggle_status
      post  :quick_purchase_item
    end
  end

  get '/availability', to: 'pages#availability', as: 'availability_dashboard'
  get '/financials', to: 'pages#financials', as: 'financials_dashboard'
  get '/normativas', to: 'pages#normativas', as: 'normativas'
  get '/suspended', to: 'pages#suspended', as: 'suspended_company'

  # Gestión de Suscripciones, Stripe y Módulos
  resources :subscriptions, only: [:index] do
    collection do
      post :checkout
      post :portal
      post :report_payment
      post :change_plan
      post :cancel_scheduled_plan
      get  :modules
      patch :update_modules
      get  :calculator
    end
  end
  get '/modules', to: 'subscriptions#modules', as: 'company_modules'
  patch '/modules', to: 'subscriptions#update_modules', as: 'update_company_modules'
  get '/subscriptions/calculator', to: 'subscriptions#calculator', as: 'subscription_calculator'
  post '/stripe_webhooks', to: 'stripe_webhooks#create'


  # Gestión de Caja General / Fondo de la Banda (Opcional por empresa)
  resources :cash_adjustments do
    member do
      post :void
    end
  end
  get '/caja', to: 'cash_adjustments#index', as: 'cash_register'
  post '/caja/toggle', to: 'cash_adjustments#toggle_cash_fund', as: 'toggle_cash_fund'

  resources :clients do
    collection do
      get :debts
    end
    member do
      get  :debt
      post :record_debt_payment
      post :reconcile_gig
      post :reconcile_account
    end
  end
  resources :gig_payments, only: [:index, :edit, :update, :destroy] do
    member do
      get :receipt
      post :approve
      post :reject
      post :void
    end
    collection do
      post :create_split
    end
  end

  resources :financial_audit_logs, only: [:index]
  get '/auditoria', to: 'financial_audit_logs#index', as: 'financial_audit_logs_dashboard'

  # Copiloto Inteligente GigAI (Google Gemini)
  post '/ai_copilot/message', to: 'ai_copilot#message', as: 'ai_copilot_message'
  get  '/ai_copilot/diagnostic', to: 'ai_copilot#diagnostic', as: 'ai_copilot_diagnostic'
  post '/ai_copilot/quick_action', to: 'ai_copilot#quick_action', as: 'ai_copilot_quick_action'
  
  namespace :client do
    resources :gigs, only: [:index, :show] do
      member do
        post :request_upsell
        post :report_payment
      end
    end
  end

  # Portal Público de Clientes (Acceso mediante token seguro de WhatsApp)
  get '/portal/:token', to: 'portals#show', as: 'public_portal'
  get '/portal/:token/access', to: 'portals#access', as: 'access_public_portal'
  post '/portal/:token/login', to: 'portals#login', as: 'login_public_portal'
  post '/portal/:token/setup_password', to: 'portals#setup_password', as: 'setup_password_public_portal'
  get '/portal/:token/receipt/:payment_id', to: 'portals#payment_receipt', as: 'public_portal_receipt'
  get '/portal/:token/worker/:worker_id', to: 'portals#worker_profile', as: 'public_portal_worker'
  post '/portal/:token/sign', to: 'portals#sign_contract', as: 'sign_public_portal_contract'
  post '/portal/:token/request_upsell', to: 'portals#request_upsell', as: 'request_public_portal_upsell'
  post '/portal/:token/report_payment', to: 'portals#report_payment', as: 'report_public_portal_payment'

  # Presupuestos de Clientes y Métodos de Pago
  resources :client_quotes
  get '/q/:token', to: 'client_quotes#public_show', as: 'public_client_quote'
  post '/q/:token/submit', to: 'client_quotes#public_submit', as: 'submit_public_client_quote'
  get '/q/:token/access', to: 'client_quotes#access', as: 'access_public_client_quote'
  post '/q/:token/setup_password', to: 'client_quotes#setup_password', as: 'setup_password_public_client_quote'

  # Configuración de Métodos de Pago de la Empresa
  get '/payment_methods_settings', to: 'payment_methods#edit', as: 'payment_methods_settings'
  patch '/payment_methods_settings', to: 'payment_methods#update'

  # Asistente y API de Tasa de Cambio Diaria (VES / USD)
  get '/api/exchange_rate', to: 'exchange_rates#show', as: 'api_exchange_rate'
  post '/api/exchange_rate/refresh', to: 'exchange_rates#refresh', as: 'api_refresh_exchange_rate'

  resources :gig_upsell_requests, only: [:destroy] do
    member do
      post :approve
      post :reject
      post :revert
    end
  end

  resources :staff_combos, only: [:index, :create, :destroy]

  resources :gigs, only: [:index, :new, :create, :destroy, :show, :edit, :update] do
    member do
      get :load_in_checklist
      get :closeout
      post :process_closeout
      post :add_kit
      post :assign_staff
      delete :remove_staff
      patch :update_staff_pay
      get :print_contract
      get :flashcard
      patch :adjust_price
      post :add_upsell
      post :save_profit_to_goal
      post :scan_equipment, to: 'inventory_scans#scan_gig'
    end
    resources :gig_timeline_items, only: [:create, :destroy]
    resources :gig_items, only: [:create, :destroy]
    resources :gig_payments, only: [:index, :new, :create]
    resources :fund_allocations, only: [:create, :destroy]
    resources :fund_allocations, only: [] do
      resources :fund_expenses, only: [:create, :destroy]
    end
  end
  resources :gig_items, only: [] do
    member do
      patch :toggle
      post :report_damage
      patch :update_quantities
      post :report_lost
    end
  end

  resources :items do
    collection do
      get :qr_labels
      post :assign_to_gig
    end
    member do
      get :qr_labels
      post :report_damage
    end
    resources :inventory_items, only: [:update]
  end
  post '/inventory_scans/lookup', to: 'inventory_scans#lookup', as: :inventory_qr_lookup
  resources :categories, only: [:create, :destroy]
  resources :sub_categories, only: [:create, :destroy]
  resources :maintenance_records, only: [:index, :new, :create, :edit, :update]

  get '/investments/report', to: 'investments#report', as: 'investments_report'
  resources :investments

  resources :standard_upsells

  resources :preset_budgets do
    member do
      get :print
    end
  end

  resources :kits do
    member do
      post :add_item
      delete 'remove_item/:item_id', to: 'kits#remove_item', as: 'remove_item'
    end
  end
  resources :users, only: [:index, :edit, :update, :show] do
    collection do
      post :create_worker
    end
    member do
      patch :update_role
      post :claim_account
    end
  end
  resources :employee_payments, only: [:index, :new, :create, :edit, :update, :destroy] do
    collection do
      get :new_worker_report
      post :create_worker_report
      post :reset_balance
    end
    member do
      get :receipt
      post :approve
      post :reject
      post :void
    end
  end
  # Staff: view only their assigned gigs
  get '/my_gigs', to: 'gigs#my', as: 'my_gigs'
  # Staff & Musician: view their payments and balances
  get '/my_payments', to: 'pages#my_payments', as: 'my_payments'
  get '/help', to: 'pages#help', as: 'help'

  resources :notifications, only: [:index, :create, :destroy] do
    member do
      post :mark_as_read
    end
    collection do
      post :mark_all_as_read
    end
  end
end