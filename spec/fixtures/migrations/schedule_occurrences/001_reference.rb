# frozen_string_literal: true

Sequel.migration do
  up do
    create_table(:schedule_occurrences) do
      primary_key :id
      Integer :task_id
    end
    self[:schedule_occurrences].insert(task_id: self[:tasks].max(:id))
  end

  down do
    drop_table(:schedule_occurrences)
  end
end
