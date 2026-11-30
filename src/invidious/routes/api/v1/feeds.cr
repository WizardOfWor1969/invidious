module Invidious::Routes::API::V1::Feeds
  def self.trending(env)
    locale = env.get("preferences").as(Preferences).locale

    env.response.content_type = "application/json"

    region = env.params.query["region"]?
    trending_type = env.params.query["type"]?

    begin
      trending, _ = Invidious::Feeds::Trending.fetch(trending_type, region, locale)
    rescue ex
      return Errors.error_json(500, ex)
    end

    # zeus: mark "Includes paid promotion" videos (Playlet title prefix)
    trending = Invidious::PaidPromotion.mark(trending)

    videos = JSON.build do |json|
      json.array do
        trending.each do |video|
          video.to_json(locale, json)
        end
      end
    end

    videos
  end

  def self.popular(env)
    locale = env.get("preferences").as(Preferences).locale

    env.response.content_type = "application/json"

    if !CONFIG.popular_enabled
      error_message = {"error" => "Administrator has disabled this endpoint."}.to_json
      haltf env, 403, error_message
    end

    # zeus: "[PAID PROMOTION] " title prefix (Playlet)
    popular = popular_videos
    popular = Invidious::PaidPromotion.prefix_titles(popular, Invidious::PaidPromotion.flagged_ids(popular))

    JSON.build do |json|
      json.array do
        popular.each do |video|
          video.to_json(locale, json)
        end
      end
    end
  end
end
