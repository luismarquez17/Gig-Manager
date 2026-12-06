# frozen_string_literal: true

class AddLiveLogisticsAndQrFields < ActiveRecord::Migration[7.1]
  class MigrationItem < ActiveRecord::Base
    self.table_name = "items"
  end

  class MigrationInventoryItem < ActiveRecord::Base
    self.table_name = "inventory_items"
  end

  def up
    add_column :items, :storage_location, :string unless column_exists?(:items, :storage_location)
    add_column :items, :image_base64, :text unless column_exists?(:items, :image_base64)
    add_column :items, :packing_photo_base64, :text unless column_exists?(:items, :packing_photo_base64)
    add_column :items, :qr_token, :string unless column_exists?(:items, :qr_token)
    add_index :items, :qr_token, unique: true unless index_exists?(:items, :qr_token, unique: true)

    add_column :inventory_items, :qr_token, :string unless column_exists?(:inventory_items, :qr_token)
    add_column :inventory_items, :storage_location, :string unless column_exists?(:inventory_items, :storage_location)
    add_column :inventory_items, :notes, :string unless column_exists?(:inventory_items, :notes)
    add_index :inventory_items, :qr_token, unique: true unless index_exists?(:inventory_items, :qr_token, unique: true)

    unless table_exists?(:gig_item_scans)
      create_table :gig_item_scans do |t|
        t.references :gig_item, null: false, foreign_key: true
        t.references :inventory_item, null: false, foreign_key: true
        t.datetime :loaded_at
        t.datetime :returned_at
        t.bigint :loaded_by_id
        t.bigint :returned_by_id
        t.timestamps
      end

      add_index :gig_item_scans, [:gig_item_id, :inventory_item_id], unique: true, name: "idx_gig_item_scans_unique"
      add_index :gig_item_scans, :loaded_by_id
      add_index :gig_item_scans, :returned_by_id
    end

    MigrationItem.reset_column_information
    MigrationInventoryItem.reset_column_information

    MigrationItem.where(qr_token: [nil, ""]).find_each do |item|
      token = generate_unique_token(MigrationItem, "GMI")
      item.update_columns(qr_token: token)
    end

    MigrationInventoryItem.where(qr_token: [nil, ""]).find_each do |unit|
      token = generate_unique_token(MigrationInventoryItem, "GMU")
      unit.update_columns(qr_token: token)
    end
  end

  def down
    drop_table :gig_item_scans if table_exists?(:gig_item_scans)

    remove_index :inventory_items, :qr_token if index_exists?(:inventory_items, :qr_token, unique: true)
    remove_column :inventory_items, :notes if column_exists?(:inventory_items, :notes)
    remove_column :inventory_items, :storage_location if column_exists?(:inventory_items, :storage_location)
    remove_column :inventory_items, :qr_token if column_exists?(:inventory_items, :qr_token)

    remove_index :items, :qr_token if index_exists?(:items, :qr_token, unique: true)
    remove_column :items, :qr_token if column_exists?(:items, :qr_token)
    remove_column :items, :packing_photo_base64 if column_exists?(:items, :packing_photo_base64)
    remove_column :items, :image_base64 if column_exists?(:items, :image_base64)
    remove_column :items, :storage_location if column_exists?(:items, :storage_location)
  end

  private

  def generate_unique_token(klass, prefix)
    loop do
      candidate = "#{prefix}-#{SecureRandom.alphanumeric(8).upcase}"
      return candidate unless klass.exists?(qr_token: candidate)
    end
  end
end
