# frozen_string_literal: true

require "rqrcode"

# Generates clean inline SVG QR codes using pure-Ruby rqrcode without external HTTP calls.
class QrSvgGenerator
  def self.svg_for(payload, module_px: 4, color: "0f172a", quiet_zone: 2)
    return "" if payload.blank?

    qr = RQRCode::QRCode.new(payload.to_s, level: :m)
    svg = qr.as_svg(
      color: color,
      shape_rendering: "crispEdges",
      module_size: module_px,
      standalone: true,
      use_path: true,
      viewbox: true,
      offset: quiet_zone
    )
    svg.html_safe
  end
end
