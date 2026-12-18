class AddAnalyticsOptOutToUsers < ActiveRecord::Migration[8.1]
  ## Google Analytics turned off on the privacy page by a logged-in user: applies wherever the user logs in
  ## (see analytics_off? in ApplicationController).
  def change
    add_column :users, :analytics_opt_out, :boolean, default: false, null: false
  end
end
