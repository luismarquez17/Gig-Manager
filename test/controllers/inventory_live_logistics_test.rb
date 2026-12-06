# frozen_string_literal: true

require "test_helper"
require "base64"

class InventoryLiveLogisticsTest < ActionDispatch::IntegrationTest
  ONE_BY_ONE_PNG_BYTES = Base64.decode64(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
  ).freeze

  setup do
    @company = companies(:one)
    @company.update!(trial_ends_at: 30.days.from_now, subscription_status: "active", status: :active)
    @other_company = Company.create!(
      name: "Empresa Secundaria QR",
      slug: "empresa-sec-#{SecureRandom.hex(4)}",
      subscription_status: "trialing",
      trial_ends_at: 30.days.from_now
    )
    @leader = users(:one)
    @staff = users(:two)
    @client_user = users(:client_user)

    @item = Item.create!(
      company: @company,
      name: "Corneta QSC K12.2",
      category: "Cornetas",
      status: "Excelente",
      quantity: 2,
      storage_location: "Rack Audio Principal",
      notes: "Incluye cable PowerCon azul"
    )
    @unit1, @unit2 = @item.inventory_items.order(:id).to_a

    @other_item = Item.create!(
      company: @other_company,
      name: "Consola Secreta Otro Tenant",
      category: "Consolas",
      status: "Excelente",
      quantity: 1
    )
    @other_unit = @other_item.inventory_items.first

    @client = Client.create!(company: @company, name: "Boda Test QR", phone: "04141112233")
    @gig = Gig.create!(company: @company, client: @client, amount: 800, date: Date.current)
    @gig_item = GigItem.create!(gig: @gig, item: @item, quantity: 2)
  end

  test "creates item and units with unique QR tokens, location, and Base64 photos" do
    sign_in @leader

    assert_match(/\AGMI-[A-Z0-9]{8}\z/, @item.qr_token)
    assert_match(/\AGMU-[A-Z0-9]{8}\z/, @unit1.qr_token)
    assert_not_equal @unit1.qr_token, @unit2.qr_token

    png_file = Tempfile.new(["equip", ".png"])
    png_file.binmode
    png_file.write(ONE_BY_ONE_PNG_BYTES)
    png_file.rewind

    packing_file = Tempfile.new(["packing", ".png"])
    packing_file.binmode
    packing_file.write(ONE_BY_ONE_PNG_BYTES)
    packing_file.rewind

    assert_difference -> { Item.count }, 1 do
      post items_url, params: {
        item: {
          name: "Micrófono Shure Beta 58",
          category: "Microfonos",
          status: "Excelente",
          quantity: 3,
          storage_location: "Maleta Negra #1",
          notes: "Con pinza",
          image_upload: Rack::Test::UploadedFile.new(png_file.path, "image/png"),
          packing_photo_upload: Rack::Test::UploadedFile.new(packing_file.path, "image/png")
        }
      }
    end

    assert_redirected_to items_url
    created = Item.order(:id).last
    assert_equal "Maleta Negra #1", created.storage_location
    assert created.image_base64.start_with?("data:image/png;base64,")
    assert created.packing_photo_base64.start_with?("data:image/png;base64,")
    assert_equal 3, created.inventory_items.count
    assert created.inventory_items.all? { |u| u.qr_token.present? }
  ensure
    png_file&.close!
    packing_file&.close!
  end

  test "warehouse radar summarizes in-field, pending returns, 7-day conflicts, and filters index" do
    sign_in @leader

    # Simulate loaded item yesterday not yet returned
    yesterday_gig = Gig.create!(company: @company, client: @client, amount: 400, date: Date.yesterday)
    GigItem.create!(gig: yesterday_gig, item: @item, quantity: 1, loaded_quantity: 1, returned_quantity: 0)

    # Create 2nd gig today causing stock conflict (total today+next 7 days > 2 or today >= 3)
    second_gig = Gig.create!(company: @company, client: @client, amount: 600, date: Date.current + 2.days)
    third_gig = Gig.create!(company: @company, client: @client, amount: 600, date: Date.current + 2.days)
    GigItem.create!(gig: second_gig, item: @item, quantity: 2)
    GigItem.create!(gig: third_gig, item: @item, quantity: 1)

    radar = WarehouseRadarService.new(company: @company).summary
    assert_equal 1, radar[:in_field_units]
    assert_equal 1, radar[:pending_return_units]
    assert_equal 1, radar[:pending_return_gigs].size
    assert radar[:pending_return_gigs].first[:overdue]
    assert_equal 1, radar[:upcoming_risks].size
    assert_equal 1, radar[:upcoming_risks].first[:missing]

    get items_url
    assert_response :success
    assert_includes response.body, "Rack Audio Principal"
    assert_includes response.body, "Escanear QR"
    assert_includes response.body, "Retornos Pendientes"
    assert_includes response.body, 'data-tour="items-radar"'
    assert_includes response.body, 'data-tour="items-qr-scan-btn"'
    assert_includes response.body, 'data-tour="items-qr-labels-btn"'

    get items_url(radar: "pending_returns")
    assert_response :success
    assert_includes response.body, @item.name
  end

  test "renders printable QR labels sheet for physical units and master stickers" do
    sign_in @leader

    get qr_labels_items_url
    assert_response :success
    assert_includes response.body, "<svg"
    assert_includes response.body, @unit1.qr_token
    assert_includes response.body, @unit2.qr_token

    get qr_labels_item_url(@item, scope: "master_only", size: "compact")
    assert_response :success
    assert_includes response.body, @item.qr_token
  end

  test "lookup resolves QR token or serial inside tenant and blocks cross-tenant lookup" do
    sign_in @leader

    @unit1.update!(serial_number: "QSC-SN-991")

    post inventory_qr_lookup_url, params: { code: @unit1.qr_token }, as: :json
    assert_response :success
    body = JSON.parse(response.body)
    assert_equal true, body["success"]
    assert_equal @item.name, body["item_name"]
    assert_equal 1, body["unit_number"]
    assert_equal "Rack Audio Principal", body["storage_location"]

    # Serial lookup (case-insensitive)
    post inventory_qr_lookup_url, params: { code: "qsc-sn-991" }, as: :json
    assert_response :success
    assert_equal @unit1.id, JSON.parse(response.body)["inventory_item_id"]

    # Cross-tenant isolation
    post inventory_qr_lookup_url, params: { code: @other_unit.qr_token }, as: :json
    assert_response :not_found
  end

  test "scanning QR in load and return mode tracks exact physical units and catches errors" do
    sign_in @leader

    # 1. Load unit 1 by QR
    post scan_equipment_gig_url(@gig), params: { code: @unit1.qr_token, mode: "load" }, as: :json
    assert_response :success
    data = JSON.parse(response.body)
    assert_equal "loaded", data["status"]
    assert_equal 1, data.dig("gig_item", "loaded_quantity")

    # 2. Duplicate scan of SAME physical unit 1 must NOT double count
    post scan_equipment_gig_url(@gig), params: { code: @unit1.qr_token, mode: "load" }, as: :json
    assert_response :unprocessable_entity
    assert_equal "already_scanned", JSON.parse(response.body)["status"]
    assert_equal 1, @gig_item.reload.loaded_quantity

    # 3. Attempting to load damaged unit 2 must be blocked
    @unit2.update!(status: :damaged)
    post scan_equipment_gig_url(@gig), params: { code: @unit2.qr_token, mode: "load" }, as: :json
    assert_response :unprocessable_entity
    assert_equal "blocked_damaged", JSON.parse(response.body)["status"]

    # 4. Unit 1 checked out in @gig cannot be loaded into another gig until returned
    another_gig = Gig.create!(company: @company, client: @client, amount: 500, date: Date.current)
    GigItem.create!(gig: another_gig, item: @item, quantity: 1)
    post scan_equipment_gig_url(another_gig), params: { code: @unit1.qr_token, mode: "load" }, as: :json
    assert_response :unprocessable_entity
    assert_equal "conflict_other_gig", JSON.parse(response.body)["status"]

    # 5. Return unit 1 on @gig
    post scan_equipment_gig_url(@gig), params: { code: @unit1.qr_token, mode: "return" }, as: :json
    assert_response :success
    ret_data = JSON.parse(response.body)
    assert_equal "returned", ret_data["status"]
    assert_equal 1, ret_data.dig("gig_item", "returned_quantity")
    assert_nil @unit1.active_out_scan

    # 6. Duplicate return rejected cleanly
    post scan_equipment_gig_url(@gig), params: { code: @unit1.qr_token, mode: "return" }, as: :json
    assert_response :unprocessable_entity
    assert_equal "already_returned", JSON.parse(response.body)["status"]
  end

  test "unlisted item warning and leader quick-add vs assigned staff permission" do
    cable = Item.create!(company: @company, name: "Cable XLR 10m", category: "Cables", status: "Excelente", quantity: 4)

    # Assigned staff can scan items in checklist, cannot bypass unlisted unless leader
    StaffAssignment.create!(gig: @gig, user: @staff, agreed_amount: 40)
    sign_in @staff

    post scan_equipment_gig_url(@gig), params: { code: cable.qr_token, mode: "load", allow_unlisted: true }, as: :json
    assert_response :unprocessable_entity
    assert_equal "not_in_checklist", JSON.parse(response.body)["status"]
    assert_equal false, JSON.parse(response.body)["can_add_as_leader"]

    # Staff can scan assigned item by Master QR
    post scan_equipment_gig_url(@gig), params: { code: @item.qr_token, mode: "load" }, as: :json
    assert_response :success
    assert_equal 1, @gig_item.reload.loaded_quantity

    # Unassigned staff cannot scan another gig
    unassigned_gig = Gig.create!(company: @company, client: @client, amount: 300, date: Date.current)
    post scan_equipment_gig_url(unassigned_gig), params: { code: @item.qr_token, mode: "load" }, as: :json
    assert_response :forbidden

    # Leader can quick-add unlisted item and load it in 1 step
    sign_in @leader
    post scan_equipment_gig_url(@gig), params: { code: cable.qr_token, mode: "load", allow_unlisted: true }, as: :json
    assert_response :success
    added_gi = @gig.gig_items.find_by(item: cable)
    assert_not_nil added_gi
    assert_equal 1, added_gi.loaded_quantity
  end

  test "manual update_quantities return closes active QR unit scans so radar updates" do
    sign_in @leader

    post scan_equipment_gig_url(@gig), params: { code: @unit1.qr_token, mode: "load" }, as: :json
    assert_response :success
    assert_not_nil @unit1.active_out_scan

    patch update_quantities_gig_item_url(@gig_item), params: { loaded_quantity: 1, returned_quantity: 1 }, as: :json
    assert_response :success
    assert_nil @unit1.reload.active_out_scan
  end

  test "gig show renders QR scanner, live progress bar, location, and packing preview for staff and leader" do
    @item.update!(packing_photo_base64: "data:image/png;base64,#{Base64.strict_encode64(ONE_BY_ONE_PNG_BYTES)}")
    StaffAssignment.create!(gig: @gig, user: @staff, agreed_amount: 50)

    [ @leader, @staff ].each do |actor|
      sign_in actor
      get gig_url(@gig)
      assert_response :success
      assert_includes response.body, "Escanear Carga QR"
      assert_includes response.body, "Progreso de Carga"
      assert_includes response.body, "Rack Audio Principal"
      assert_includes response.body, "Cómo se guarda"
      assert_includes response.body, "gm-qr-modal"
      assert_includes response.body, 'data-tour="gig-qr-scan-btn"'
    end
  end

  test "item show renders QR sticker and report_damage JSON marks specific physical unit" do
    sign_in @leader

    get item_url(@item)
    assert_response :success
    assert_includes response.body, @item.qr_token
    assert_includes response.body, @unit1.qr_token

    assert_difference -> { MaintenanceRecord.count }, 1 do
      post report_damage_item_url(@item), params: {
        inventory_item_id: @unit2.id,
        description: "Conector Speakon flojo"
      }, as: :json
    end
    assert_response :success
    assert_equal "damaged", @unit2.reload.status
  end
end
