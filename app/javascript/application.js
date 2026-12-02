// The web UI's JavaScript (design §17). Pages stay server-rendered: Turbo is loaded for
// frames only (Drive is off, so links and forms behave as before), and Stimulus
// controllers add behaviour where a page asks for it (data-controller).
import { Turbo } from "@hotwired/turbo-rails"
import "controllers"

Turbo.session.drive = false
