module CloudCut
  module Exporter

    # Keep a reference to prevent garbage collection closing the dialog.
    @export_dialog = nil

    def self.show_export_dialog
      model = Sketchup.active_model
      unless model
        UI.messagebox("No model is open.")
        return
      end

      selection = model.selection
      solids = GeometryExtractor.find_solids_in_selection(selection)
      non_solids = GeometryExtractor.find_non_solids_in_selection(selection)

      if solids.empty?
        if non_solids.empty?
          UI.messagebox(
            "No solid groups or components selected.\n\n" \
            "Select one or more groups/components that SketchUp considers 'Solid' " \
            "(shown in Entity Info), then try again."
          )
        else
          highlight_non_solids(non_solids)
          names = non_solid_names(non_solids)
          UI.messagebox(
            "These selected parts are not solid, so there's nothing to export:\n  #{names.join("\n  ")}\n\n" \
            "They're now outlined in red in the model. Each part must be a single " \
            "'Solid' group/component (check Entity Info). Fix them and try again."
          )
        end
        return
      end

      # Some valid solids exist. Outline any non-solid parts in red and warn
      # the user, then proceed to export the solids they can actually use.
      unless non_solids.empty?
        highlight_non_solids(non_solids)
        names = non_solid_names(non_solids)
        UI.messagebox(
          "Some selected parts are not solid and will be skipped:\n  #{names.join("\n  ")}\n\n" \
          "They're now outlined in red in the model. The remaining solid parts " \
          "will be exported."
        )
      end

      # Reject non-uniform scale: arcs and circles become ellipses under
      # anisotropic scale, which can't be faithfully represented as CNC
      # toolpaths. Users must reset or bake scale before exporting.
      non_uniform = solids.reject { |s| GeometryExtractor.uniform_scale?(s[:transform]) }
      unless non_uniform.empty?
        names = non_uniform.map { |s| part_name(s[:entity]) || "(unnamed)" }.uniq.sort
        UI.messagebox(
          "Non-uniform scale detected on:\n  #{names.join("\n  ")}\n\n" \
          "Circles and arcs cannot be faithfully exported when X/Y/Z scales differ. " \
          "Reset the scale (right-click → Scale → Reset Scale) or explode and re-group " \
          "to bake the scale into the geometry, then export again."
        )
        return
      end

      # Gather metadata for the dialog
      parts_info = []
      unnamed_count = 0
      solids.each do |s|
        entity = s[:entity]
        transform = s[:transform]

        name = part_name(entity)
        unless name
          unnamed_count += 1
          name = "Solid_%03d" % unnamed_count
        end

        classified = GeometryExtractor.classify_faces(entity.definition.entities, transform)
        thickness_in = classified ? classified[:thickness] : 0.0
        thickness_mm = Units.inches_to_mm(thickness_in)

        material_name = entity.material ? entity.material.display_name : "(none)"

        # Extract contours now so the dialog can show each part's footprint and
        # the same operations get reused at export time (no double extraction).
        # A part with pockets on both faces is exported with a warning (its
        # underside pockets aren't cut), or left out when its walls are
        # sloped; the dialog says which under the part's name.
        warnings = GeometryExtractor.part_warnings(classified)
        notes = warnings.map { |w| w[:message] }
        begin
          operations = classified ? GeometryExtractor.extract_contours(classified, transform) : []
        rescue GeometryExtractor::NotASheetPart => e
          operations = []
          warnings = []
          notes = ["#{e.message}. It's left out of the export."]
        end

        width_mm = 0.0
        height_mm = 0.0
        unless operations.empty?
          bbox = JsonBuilder.compute_component_bbox(
            ExportComponent.new(name, nil, operations, nil), "mm"
          )
          width_mm = bbox[:width]
          height_mm = bbox[:height]
        end

        parts_info << {
          name: name,
          guid: export_guid(entity, s[:ancestor_pids]),
          thickness_in: thickness_in,
          thickness_mm: thickness_mm,
          material: material_name,
          operations: operations,
          warnings: warnings,
          notes: notes,
          width_mm: width_mm,
          height_mm: height_mm
        }
      end

      # Cluster near-identical thicknesses so floating-point drift on the
      # stock plane doesn't split one nominal thickness into two groups.
      cluster_thicknesses(parts_info)

      # Unique materials and thicknesses
      materials = parts_info.map { |p| p[:material] }.uniq.sort
      thicknesses = parts_info.map { |p| p[:canonical_thickness_mm].round(2) }.uniq.sort

      default_unit = default_output_unit

      # Build parts JSON for the dialog
      parts_json = parts_info.map { |p|
        "{\"name\":#{json_str(p[:name])},\"thickness\":#{p[:canonical_thickness_mm].round(2)},\"material\":#{json_str(p[:material])},\"width\":#{p[:width_mm].round(2)},\"height\":#{p[:height_mm].round(2)},\"notes\":#{JSON.generate(p[:notes])}}"
      }.join(",")

      materials_json = materials.map { |m| json_str(m) }.join(",")
      thicknesses_json = thicknesses.map { |t| t.to_s }.join(",")

      html_path = File.join(__dir__.force_encoding('UTF-8'), "html", "export_dialog.html")

      @export_dialog.close if @export_dialog

      # SketchUp restores the last size saved under preferences_key, so the key
      # changes whenever the default size does; otherwise existing users keep
      # the old size. 860 fits the dialog with the send-status line showing.
      dialog = UI::HtmlDialog.new(
        dialog_title: "CloudCut v#{EXTENSION.version}",
        preferences_key: "CloudCut_Exporter_v2",
        width: 500,
        height: 860,
        resizable: true
      )

      dialog.add_action_callback("initData") do |_ctx|
        js = "initDialog([#{parts_json}], [#{materials_json}], [#{thicknesses_json}], #{json_str(default_unit)}, #{json_str(EXTENSION.version)}, #{json_str(export_base_name)});"
        dialog.execute_script(js)
      end

      dialog.add_action_callback("doExport") do |_ctx, options_json|
        begin
          options = JSON.parse(options_json)
          perform_export(options, solids, parts_info)
        rescue => e
          UI.messagebox("Export failed: #{e.message}")
        end
      end

      dialog.add_action_callback("doSend") do |_ctx, options_json|
        begin
          send_export(JSON.parse(options_json), parts_info, dialog)
        rescue => e
          dialog.execute_script("onSendError(#{json_str("Send failed: #{e.message.to_s.gsub(/\s+/, " ")}")});")
        end
      end

      dialog.add_action_callback("doCancel") do |_ctx|
        dialog.close
      end

      dialog.set_file(html_path)
      dialog.show

      @export_dialog = dialog
    end

    def self.perform_export(options, solids, parts_info)
      built = build_export_groups(options, parts_info)
      return unless built
      unit, format, thickness_groups = built

      base_name = export_base_name(options["name"])
      ext = format == "svg" ? "svg" : "json"

      thickness_groups.each do |thickness_mm, components|
        default_filename = "#{thickness_file_stem(base_name, thickness_mm, unit)}.#{ext}"

        path = UI.savepanel("Save #{ext.upcase} File", "", default_filename)
        next unless path

        # Ensure correct extension
        path += ".#{ext}" unless path.downcase.end_with?(".#{ext}")

        content = if format == "svg"
          SvgBuilder.build_svg(components, unit, thickness_mm)
        else
          JsonBuilder.build_json(components, unit, thickness_mm)
        end

        File.write(path, content)
      end

      @export_dialog.close if @export_dialog

      choice = UI.messagebox(
        "Export complete!\n\nOpen CloudCut to process your file?",
        MB_OKCANCEL
      )
      UI.openURL("https://app.cloudcut.cam") if choice == IDOK
    end

    # Send to CloudCut: POST every thickness group as one handoff, then open the
    # shop link it returns, where the signed-in user claims the jobs. The dialog
    # stays open (buttons disabled) until the request finishes, so a failure
    # leaves Save JSON right there as the fallback.
    def self.send_export(options, parts_info, dialog)
      built = build_export_groups(options, parts_info)
      unless built
        dialog.execute_script("onSendDone();")
        return
      end
      unit, _format, thickness_groups = built

      base_name = export_base_name(options["name"])
      files = thickness_groups.map do |thickness_mm, components|
        {
          "name" => thickness_file_stem(base_name, thickness_mm, unit),
          "content" => JSON.parse(JsonBuilder.build_json(components, unit, thickness_mm))
        }
      end
      payload = {
        "source" => { "app" => "sketchup", "version" => EXTENSION.version },
        "files" => files
      }

      request = Sketchup::Http::Request.new("#{CLOUDCUT_API_URL}/v1/handoffs", Sketchup::Http::POST)
      request.headers = { "Content-Type" => "application/json",
                          "User-Agent" => "CloudCut-Exporter/#{EXTENSION.version}" }
      request.body = JSON.generate(payload)

      # Hold a reference: an unreferenced request can be garbage-collected
      # before its callback fires.
      @send_request = request
      request.start do |_req, response|
        @send_request = nil
        url = handoff_url(response)
        if url
          UI.openURL(url)
          @export_dialog.close if @export_dialog
        else
          dialog.execute_script("onSendError(#{json_str(send_error_message(response))});")
        end
      end
    rescue => e
      @send_request = nil
      dialog.execute_script("onSendError(#{json_str("Couldn't reach CloudCut (#{e.message.to_s.gsub(/\s+/, " ")}).")});")
    end

    # Apply the dialog's filters and group the chosen parts by thickness.
    # Returns [unit, format, { thickness_mm => [ExportComponent] }], or nil
    # after telling the user why there's nothing to export.
    def self.build_export_groups(options, parts_info)
      format = options["format"] || "json"
      unit = options["units"] || "mm"
      selected_materials = options["materials"] || []
      selected_thicknesses = (options["thicknesses"] || []).map { |t| t.to_f }

      # Filter parts
      filtered_indices = []
      parts_info.each_with_index do |pi, idx|
        next unless selected_materials.include?(pi[:material])
        next unless selected_thicknesses.any? { |t| (t - pi[:canonical_thickness_mm].round(2)).abs < 0.01 }
        filtered_indices << idx
      end

      if filtered_indices.empty?
        UI.messagebox("No parts match the selected filters.")
        return nil
      end

      # Reuse the operations already extracted when the dialog was built,
      # grouped by canonical thickness (shared across a cluster, so no
      # rounding needed — parts in the same cluster share the exact same
      # value). Parts with nothing to cut are left out.
      thickness_groups = {}
      filtered_indices.each do |idx|
        pi = parts_info[idx]
        operations = pi[:operations]
        next if operations.nil? || operations.empty?

        component = ExportComponent.new(
          pi[:name],
          pi[:guid],
          operations,
          nil,
          pi[:warnings]
        )
        (thickness_groups[pi[:canonical_thickness_mm]] ||= []) << component
      end

      if thickness_groups.empty?
        UI.messagebox("No exportable geometry found in the selected parts.")
        return nil
      end

      [unit, format, thickness_groups]
    end

    # The name the user typed in the dialog, made safe to use as a filename;
    # falls back to the model title (the dialog's pre-filled value) if blank.
    def self.export_base_name(requested = nil)
      name = requested.to_s.gsub(/[\x00-\x1f\\\/:*?"<>|]/, "_").strip
      return name unless name.empty?

      title = Sketchup.active_model.title
      title.nil? || title.empty? ? "export" : title
    end

    # "Bracket_19.05mm" / "Bracket_0.75in": the saved file's name without its
    # extension, and the job name when sent to CloudCut.
    def self.thickness_file_stem(base_name, thickness_mm, unit)
      if unit == "in"
        "#{base_name}_#{Units.format_coord(thickness_mm / 25.4, "in")}in"
      else
        "#{base_name}_#{Units.format_coord(thickness_mm, "mm")}mm"
      end
    end

    # The shop link from a successful handoff response, else nil.
    def self.handoff_url(response)
      return nil unless response.status_code == 201
      url = JSON.parse(response.body)["url"]
      url.is_a?(String) && !url.empty? ? url : nil
    rescue StandardError
      nil
    end

    def self.send_error_message(response)
      case response.status_code
      when 0 then "Couldn't reach CloudCut. Check your internet connection."
      when 429 then "Too many exports were sent from this network recently. Wait a few minutes and try again."
      else "CloudCut couldn't accept the export (HTTP #{response.status_code})."
      end
    end

    private

    # Generate a unique, stable identifier for an exported instance. Uses
    # entity.persistent_id (guaranteed unique per entity within a model) and
    # prefixes ancestor persistent_ids when an entity is reached through
    # multiple parent paths (nested shared-definition case), ensuring each
    # world-space placement gets a distinct sourceGuid.
    def self.export_guid(entity, ancestor_pids)
      path = ancestor_pids + [entity.persistent_id]
      path.join("/")
    end

    # Assign each part a canonical thickness shared by every other part within
    # tolerance. Prevents floating-point drift on the stock plane from splitting
    # one nominal thickness into two file groups (e.g. 0.725" landing at
    # 18.415 mm ± 1e-5 mm gets rounded to 18.41 vs 18.42).
    CLUSTER_TOLERANCE_MM = 0.05

    def self.cluster_thicknesses(parts_info)
      clusters = []

      parts_info.sort_by { |p| p[:thickness_mm] }.each do |part|
        t = part[:thickness_mm]
        cluster = clusters.find { |c| (c[:canonical_mm] - t).abs <= CLUSTER_TOLERANCE_MM }
        if cluster
          cluster[:parts] << part
          cluster[:canonical_mm] =
            cluster[:parts].inject(0.0) { |s, p| s + p[:thickness_mm] } / cluster[:parts].length.to_f
        else
          clusters << { canonical_mm: t, parts: [part] }
        end
      end

      clusters.each do |cluster|
        canonical_mm = cluster[:canonical_mm]
        cluster[:parts].each do |part|
          part[:canonical_thickness_mm] = canonical_mm
          part[:canonical_thickness_in] = canonical_mm / 25.4
        end
      end
    end

    # Display names for the non-solid parts (each a { entity:, transform: }
    # hash), falling back to a label for parts the user never named.
    def self.non_solid_names(non_solids)
      non_solids.map { |s| part_name(s[:entity]) || "(unnamed)" }.uniq.sort
    end

    def self.json_str(s)
      "\"#{s.to_s.gsub("\\", "\\\\\\\\").gsub("\"", "\\\"")}\""
    end

  end
end
