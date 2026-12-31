# frozen_string_literal: true

Sequel.migration do
  change do
    alter_table(:tasks) do
      add_column :execution_token, String
      add_column :attempt_id, Integer
    end
  end
end
