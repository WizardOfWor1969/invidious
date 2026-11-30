module Invidious::Database::Migrations
  # zeus: cache of YouTube's "Includes paid promotion" flag per video, so
  # search results and channel listings only look each video up once a
  # week. UNLOGGED like `videos`: it's a cache, losing it is harmless.
  class CreatePaidPromotionCache < Migration
    version 12

    def up(conn : DB::Connection)
      conn.exec <<-SQL
        CREATE UNLOGGED TABLE IF NOT EXISTS public.paid_promotion_cache
        (
          id text NOT NULL PRIMARY KEY,
          flagged boolean NOT NULL,
          checked timestamp with time zone NOT NULL
        );
        SQL
    end
  end
end
