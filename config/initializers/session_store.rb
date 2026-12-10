# frozen_string_literal: true

# Persistencia de sesión para navegadores móviles y PWA (iOS / Android).
# Sin `expire_after`, Rails crea una cookie temporal de sesión que Safari/iOS PWA
# elimina cada vez que el usuario cierra la app o el teléfono la suspende.
Rails.application.config.session_store :cookie_store,
  key: "_gig_manager_session",
  expire_after: 90.days,
  same_site: :lax,
  secure: Rails.env.production?,
  httponly: true
