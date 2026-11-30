module Invidious::Database::Migrations
  # zeus: the paid_promotion_cache also caches the "Made with AI" flag.
  # Both columns are nullable: NULL = not known yet (lookup failed).
  class AddAiMadeToFlagCache < Migration
    version 13

    def up(conn : DB::Connection)
      conn.exec <<-SQL
        ALTER TABLE public.paid_promotion_cache
        ALTER COLUMN flagged DROP NOT NULL;
        SQL

      conn.exec <<-SQL
        ALTER TABLE public.paid_promotion_cache
        ADD COLUMN IF NOT EXISTS ai_made boolean;
        SQL
    end
  end
end
