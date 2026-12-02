# typed: strict
# frozen_string_literal: true

module Ui
  # The authenticated UI user (design §16 RBAC). `id` is what approval decisions record as
  # the approver; `via` names the authentication method that produced it. `teams` are the
  # teams whose runs, transcripts, and spend the user may see; nil means every team (the
  # platform team and the shared-password operator). `groups` are the identity provider
  # groups, matched against an approval request's `approvers` handles.
  class User < T::Struct
    extend T::Sig

    const :id, String
    const :via, String # password | oidc
    const :teams, T.nilable(T::Array[String]), default: nil
    const :groups, T::Array[String], default: []

    sig { returns(T::Boolean) }
    def platform?
      teams.nil?
    end

    sig { params(team: String).returns(T::Boolean) }
    def can_view?(team)
      teams.nil? || T.must(teams).include?(team)
    end

    # Viewers of the team may decide when the request names no approvers; otherwise the
    # user's id or one of their groups must match a handle (a leading "@" is ignored).
    # Platform users may always decide.
    sig { params(team: String, approvers: T::Array[String]).returns(T::Boolean) }
    def can_approve?(team, approvers)
      return false unless can_view?(team)
      return true if platform? || approvers.empty?

      handles = approvers.map { |a| a.delete_prefix("@") }
      handles.include?(id) || handles.intersect?(groups)
    end
  end
end
