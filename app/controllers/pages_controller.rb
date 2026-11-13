# app/controllers/pages_controller.rb
class PagesController < ApplicationController
  # GET / — sirve el dashboard principal
  def dashboard
    # El dashboard.html.erb contiene todo el frontend (JS/CSS inline)
    # Rails solo actúa como servidor de la página inicial
    render layout: false
  end
end
