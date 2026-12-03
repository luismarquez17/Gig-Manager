class CreateStaffCombos < ActiveRecord::Migration[7.1]
  def change
    create_table :staff_combos do |t|
      t.references :company, null: false, foreign_key: true
      t.string :name, null: false
      t.string :description

      t.timestamps
    end

    add_index :staff_combos, [:company_id, :name], unique: true

    create_table :staff_combo_members do |t|
      t.references :staff_combo, null: false, foreign_key: true
      t.references :user, null: false, foreign_key: true
      t.decimal :agreed_amount, precision: 10, scale: 2, default: 0.0, null: false

      t.timestamps
    end

    add_index :staff_combo_members, [:staff_combo_id, :user_id], unique: true
  end
end
