//= link_tree ../images
//= link_directory ../stylesheets .css
// dashboard_boot.js y dashboard.js: el JS que hasta v3.3.122 vivía inline en
// dashboard.html.erb. Se declaran acá para que assets:precompile los emita con
// fingerprint y el navegador pueda cachearlos entre despliegues.
//= link_directory ../javascripts .js
//= link_tree ../../javascript .js
//= link_tree ../../../vendor/javascript .js
