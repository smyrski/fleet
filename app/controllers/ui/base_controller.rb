# typed: strict
# frozen_string_literal: true

module Ui
  # Shared behaviour of the web UI (design §17): every page is behind the UI authenticator,
  # renders in the UI layout, and reads the registry through `Registry::Queries`. Records
  # are scoped to the user's teams (design §16); another team's run renders a 403 page,
  # missing records a 404 page, and undeliverable signals come back as a flash message.
  class BaseController < ApplicationController
    extend T::Sig

    layout "ui"
    before_action :authenticate!
    helper_method :current_user
    rescue_from NotFound, with: :render_not_found
    rescue_from Forbidden, with: :render_forbidden

    private

    sig { void }
    def authenticate!
      user = Runtime.authenticator.authenticate(request)
      if user
        @current_user = T.let(user, T.nilable(User))
      else
        response.headers["WWW-Authenticate"] = Runtime.authenticator.challenge
        render "ui/errors/unauthorized", status: :unauthorized
      end
    end

    # Nil only while rendering the 401 page.
    sig { returns(T.nilable(User)) }
    attr_reader :current_user

    sig { returns(User) }
    def user
      T.must(@current_user)
    end

    sig { returns(::Registry::Queries) }
    def queries
      @queries ||= T.let(Runtime.queries, T.nilable(::Registry::Queries))
    end

    # The teams the user may see, as a `Queries` scope (nil: every team).
    sig { returns(T.nilable(T::Array[String])) }
    def teams
      user.teams
    end

    sig { params(team: String).void }
    def authorize_team!(team)
      raise Forbidden, "#{user.id} cannot view team #{team}" unless user.can_view?(team)
    end

    # The run, after checking the user may see its team.
    sig { params(run_id: String).returns(Fleet::Registry::RunRecord) }
    def find_run(run_id)
      run = queries.run(run_id) or raise NotFound, "unknown run #{run_id}"
      authorize_team!(run.agent.team)
      run
    end

    sig { params(error: NotFound).void }
    def render_not_found(error)
      render "ui/errors/not_found", status: :not_found, locals: { message: error.message }
    end

    sig { params(error: Forbidden).void }
    def render_forbidden(error)
      render "ui/errors/forbidden", status: :forbidden, locals: { message: error.message }
    end

    # A query parameter as a non-empty string, or nil.
    sig { params(key: Symbol).returns(T.nilable(String)) }
    def filter(key)
      value = params[key].to_s.strip
      value.empty? ? nil : value
    end
  end
end
