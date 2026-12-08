require 'json'

module CloudCut
  module Exporter

    # Data structures
    LineSeg = Struct.new(:start_pt, :end_pt)
    ArcSeg = Struct.new(:start_pt, :end_pt, :center, :radius, :clockwise, :large_arc)
    CircleSeg = Struct.new(:center, :radius)
    ExportContour = Struct.new(:segments, :is_closed, :is_outer)
    ExportOperation = Struct.new(:op_type, :cut_depth, :contours)
    # warnings: [{ code:, message: }] (e.g. "underside"), or nil
    ExportComponent = Struct.new(:name, :guid, :operations, :bbox, :warnings)

    # CloudCut API that "Send to CloudCut" posts exports to. Set the
    # CLOUDCUT_API_URL environment variable to test against a local workshop.
    CLOUDCUT_API_URL = (ENV["CLOUDCUT_API_URL"] || "https://shop.cloudcut.cam").chomp("/")

    # Load support files
    dir = __dir__.force_encoding('UTF-8')
    Sketchup.require(File.join(dir, "utils"))
    Sketchup.require(File.join(dir, "two_sided"))
    Sketchup.require(File.join(dir, "geometry_extractor"))
    Sketchup.require(File.join(dir, "path_converter"))
    Sketchup.require(File.join(dir, "svg_builder"))
    Sketchup.require(File.join(dir, "json_builder"))
    Sketchup.require(File.join(dir, "highlight"))
    Sketchup.require(File.join(dir, "dialog"))
    Sketchup.require(File.join(dir, "updater"))

    # Menu and toolbar setup
    unless @loaded
      cmd_export = UI::Command.new("Export JSON") {
        Updater.check_once
        show_export_dialog
      }
      cmd_export.small_icon = File.join(dir, "icons", "icon_16.png")
      cmd_export.large_icon = File.join(dir, "icons", "icon_24.png")
      cmd_export.tooltip = "Export JSON"
      cmd_export.status_bar_text = "Export selected solid groups/components as CNC-ready JSON files."

      menu = UI.menu("Extensions")
      submenu = menu.add_submenu("CloudCut Exporter")
      submenu.add_item(cmd_export)

      cmd_update = UI::Command.new("Check for Updates") { Updater.check_for_update(silent: false) }
      cmd_update.tooltip = "Check for updates"
      submenu.add_item(cmd_update)

      toolbar = UI::Toolbar.new("CloudCut Exporter")
      toolbar.add_item(cmd_export)
      toolbar.restore


      @loaded = true
    end

  end
end
