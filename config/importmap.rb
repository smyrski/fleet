# typed: false
# frozen_string_literal: true

# The web UI's JavaScript (design §17): the Turbo and Stimulus builds vendored in their
# gems plus app/javascript. Nothing is fetched from a CDN.
pin "application"
pin "@hotwired/turbo-rails", to: "turbo.min.js"
pin "@hotwired/stimulus", to: "stimulus.min.js"
pin "@hotwired/stimulus-loading", to: "stimulus-loading.js"
pin_all_from "app/javascript/controllers", under: "controllers"
