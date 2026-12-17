module CloudCut
  module Exporter
    module GeometryExtractor

      UNIFORM_SCALE_TOL = 0.0001

      # Matching tolerance (inches) for vertices seen from the bed when
      # merging a two-sided part's footprint.
      FOOTPRINT_TOL = 0.0001

      # A part that can't be cut from a sheet; the message says why.
      class NotASheetPart < StandardError; end

      # Find all solid groups/components in the selection, recursively.
      # Returns an array of { entity:, transform:, ancestor_pids: } hashes,
      # where transform maps points from the entity's definition space into
      # world space. Each tuple represents one world-space placement — the
      # same entity reached through multiple parent instances emits one tuple
      # per path, with distinct transforms.
      def self.find_solids_in_selection(selection)
        results = []
        selection.each do |entity|
          collect_solids(entity, results, Geom::Transformation.new, [])
        end
        results
      end

      # Find the non-solid leaf parts in the selection, recursing through
      # nested groups/components the same way find_solids_in_selection does.
      # A "non-solid part" is a group/component that SketchUp won't treat as
      # solid and that holds no nested containers of its own — i.e. a leaf the
      # user likely meant to export but can't. Assemblies (non-solid wrappers
      # around nested parts) are descended into, not flagged, so their solid
      # children still export and only their non-solid children get reported.
      # Returns an array of { entity:, transform: } hashes, where transform
      # maps the entity's definition space into the top-level selection space
      # (matching find_solids_in_selection's convention).
      def self.find_non_solids_in_selection(selection)
        results = []
        selection.each do |entity|
          collect_non_solids(entity, results, Geom::Transformation.new)
        end
        results
      end

      # Return the per-axis scale magnitudes by reading the raw matrix columns.
      # Note: Geom::Transformation#xaxis/yaxis/zaxis return UNIT vectors and so
      # can't be used for scale — their length is always 1 regardless of scale.
      def self.axis_scales(transformation)
        a = transformation.to_a
        sx = Math.sqrt(a[0] * a[0] + a[1] * a[1] + a[2] * a[2])
        sy = Math.sqrt(a[4] * a[4] + a[5] * a[5] + a[6] * a[6])
        sz = Math.sqrt(a[8] * a[8] + a[9] * a[9] + a[10] * a[10])
        [sx, sy, sz]
      end

      # True iff all three axis scales are equal magnitude. Mirrored transforms
      # still pass because column lengths are magnitudes; handedness is
      # detected separately via mirrored?.
      def self.uniform_scale?(transformation)
        sx, sy, sz = axis_scales(transformation)
        (sx - sy).abs < UNIFORM_SCALE_TOL && (sx - sz).abs < UNIFORM_SCALE_TOL
      end

      def self.mirrored?(transformation)
        a = transformation.to_a
        # Determinant of upper-left 3x3 (column-major): negative means odd flips.
        det = a[0] * (a[5] * a[10] - a[6] * a[9]) -
              a[4] * (a[1] * a[10] - a[2] * a[9]) +
              a[8] * (a[1] * a[6]  - a[2] * a[5])
        det < 0
      end

      # Transform a direction vector (rotation + scale, no translation).
      def self.transform_direction(vec, transform)
        p0 = transform * Geom::Point3d.new(0, 0, 0)
        p1 = transform * Geom::Point3d.new(vec.x, vec.y, vec.z)
        v = Geom::Vector3d.new(p1.x - p0.x, p1.y - p0.y, p1.z - p0.z)
        v.length > 1e-9 ? v.normalize : v
      end

      # Classify faces of a solid into profile, through-hole, and pocket groups.
      # entities is the definition entity list; world_transform maps those
      # entities into world space. Classification runs in world space so that
      # scale and mirror participate in thickness, face areas, and pocket
      # orientation decisions.
      def self.classify_faces(entities, world_transform = Geom::Transformation.new)
        planar_faces = []
        entities.grep(Sketchup::Face).each do |face|
          world_normal = transform_direction(face.normal, world_transform)
          world_origin = world_transform * Exporter.face_centroid(face)
          planar_faces << {
            face:   face,
            normal: [world_normal.x, world_normal.y, world_normal.z],
            origin: [world_origin.x, world_origin.y, world_origin.z],
            # Areas scale uniformly by s^2; only relative ordering matters here.
            area:   face.area
          }
        end
        return nil if planar_faces.empty?

        normal_groups = group_faces_by_normal(planar_faces)

        best_group = normal_groups.max_by { |g| g[:total_area] }
        sheet_normal = best_group[:normal]
        sheet_faces = best_group[:faces]

        sheet_faces.each do |f|
          ox, oy, oz = f[:origin]
          f[:height] = ox * sheet_normal[0] + oy * sheet_normal[1] + oz * sheet_normal[2]
        end

        height_groups = group_by_level(sheet_faces, :height, 0.0001)

        highest = height_groups.map { |h, _| h }.max
        lowest  = height_groups.map { |h, _| h }.min
        thickness = highest - lowest

        if thickness < 0.0001
          return flat_result(sheet_faces, sheet_normal)
        end

        high_faces   = []
        low_faces    = []
        pocket_faces = []

        height_groups.each do |level, faces|
          if (level - highest).abs < 0.0001
            high_faces.concat(faces)
          elsif (level - lowest).abs < 0.0001
            low_faces.concat(faces)
          else
            pocket_faces.concat(faces.map { |f| [level, f] })
          end
        end

        # Which face goes up. Pockets open toward the tool, so the face they
        # open from goes up: a pocket floor's outward normal points out of
        # the material, into the pocket, toward that face. A part with
        # pockets on both faces is laid with the busier face up (more pocket
        # floors, then more pocket area); the pockets on the underside can't
        # be reached and aren't cut (the part gets a warning). Never cut a
        # pocket from the wrong side: its depth would be wrong.
        toward_high = []
        toward_low = []
        pocket_faces.each do |level, pf|
          fn = pf[:normal]
          dot = fn[0] * sheet_normal[0] + fn[1] * sheet_normal[1] + fn[2] * sheet_normal[2]
          (dot > 0 ? toward_high : toward_low) << [level, pf]
        end
        pocket_area = lambda { |list| list.inject(0.0) { |sum, (_l, f)| sum + f[:area] } }

        pockets_open_toward_high =
          if pocket_faces.empty?
            true
          else
            TwoSided.machining_top_is_high?(
              toward_high.length, pocket_area.call(toward_high),
              toward_low.length, pocket_area.call(toward_low),
              TwoSided.high_side_is_up?(sheet_normal)
            )
          end

        if pockets_open_toward_high
          machining_top_level = highest
          bottom_faces = low_faces
          machined, underside = toward_high, toward_low
        else
          machining_top_level = lowest
          bottom_faces = high_faces
          machined, underside = toward_low, toward_high
        end

        return nil if bottom_faces.empty?

        profile_face_info = bottom_faces.max_by { |f| f[:area] }

        pocket_groups = {}
        machined.each do |level, f|
          depth = (machining_top_level - level).abs
          key = pocket_groups.keys.find { |k| (k - depth).abs < 0.0001 } || depth
          (pocket_groups[key] ||= []) << f
        end
        pocket_groups = pocket_groups.sort_by { |depth, _| depth }

        {
          profile_face:       profile_face_info[:face],
          profile_normal:     profile_face_info[:normal],
          profile_origin:     profile_face_info[:origin],
          through_hole_faces: bottom_faces,
          thickness:          thickness,
          pocket_faces:       pocket_groups,
          underside_faces:    underside.map { |_level, f| f },
          sheet_normal:       sheet_normal
        }
      end

      # Warnings for a classified part: [{ code:, message: }].
      def self.part_warnings(classified)
        return [] unless classified
        underside = classified[:underside_faces] || []
        underside.empty? ? [] : [TwoSided.underside_warning(underside.length)]
      end

      # Extract contours from classified faces, producing ExportOperation objects.
      # world_transform must match the one passed to classify_faces — all vertex
      # coordinates are transformed into world space before 2D projection.
      def self.extract_contours(classified, world_transform = Geom::Transformation.new)
        return [] unless classified

        profile_face = classified[:profile_face]
        world_normal = Geom::Vector3d.new(*classified[:profile_normal])
        origin = Geom::Point3d.new(*classified[:profile_origin])
        thickness = classified[:thickness]
        through_hole_faces = classified[:through_hole_faces]
        pocket_groups = classified[:pocket_faces]

        u_axis, v_axis = build_axes_from_normal(world_normal)

        operations = []
        drill_contours = []
        profile_contours = []
        underside_faces = classified[:underside_faces] || []

        if underside_faces.empty?
          # Profile: outer loop of the profile face
          outer_contour = extract_loop(profile_face.outer_loop, origin, u_axis, v_axis, world_transform)
          if outer_contour
            outer_contour.is_outer = true
            operations << ExportOperation.new(:profile, thickness, [outer_contour])
          end

          # Through-holes: inner loops of all bottom-side faces
          through_hole_faces.each do |face_dict|
            face_obj = face_dict[:face]
            face_obj.loops.each do |loop|
              next if loop.outer?
              contour = extract_loop(loop, origin, u_axis, v_axis, world_transform)
              next unless contour
              contour.is_outer = false

              if circle_loop?(contour)
                drill_contours << contour
              else
                profile_contours << contour
              end
            end
          end
        else
          # Pockets on both faces. The underside ones aren't cut, and the bed
          # faces have their openings in them: tracing those would cut them
          # through, and an underside dado or rabbet would notch or split the
          # outline. The outline and through-holes come instead from the
          # part's whole footprint seen from the bed: the bed faces with the
          # underside pocket floors filled in.
          footprint_contours(through_hole_faces + underside_faces, origin, u_axis, v_axis,
                             world_transform).each_with_index do |contour, i|
            if i == 0
              operations << ExportOperation.new(:profile, thickness, [contour])
            elsif circle_loop?(contour)
              drill_contours << contour
            else
              profile_contours << contour
            end
          end
        end

        unless drill_contours.empty?
          operations << ExportOperation.new(:drill, thickness, drill_contours)
        end

        unless profile_contours.empty?
          operations << ExportOperation.new(:profile, thickness, profile_contours)
        end

        # Pockets: loops of intermediate-level faces. An inner loop is kept
        # only when it borders material rising above the pocket floor (a true
        # island). Inner loops around deeper features — through-holes or
        # deeper pockets cut into the floor — are dropped: those regions get
        # machined by their own operations, and exporting them here would
        # tell CloudCut to treat them as part of this pocket.
        up_vector = Geom::Vector3d.new(
          -world_normal.x, -world_normal.y, -world_normal.z
        )
        pocket_groups.each do |depth, faces|
          pocket_contours = []
          faces.each do |face_dict|
            face_obj = face_dict[:face]
            face_obj.loops.each do |loop|
              is_outer = loop.outer?
              unless is_outer
                next unless island_loop?(loop, face_obj, up_vector, world_transform)
              end
              contour = extract_loop(loop, origin, u_axis, v_axis, world_transform)
              next unless contour
              contour.is_outer = is_outer
              pocket_contours << contour
            end
          end
          unless pocket_contours.empty?
            operations << ExportOperation.new(:pocket, depth, pocket_contours)
          end
        end

        operations
      end

      # Build a 2D projection frame whose axes lie in the face's own plane.
      #
      # We pick a world reference direction so that axis-aligned faces get a
      # stable, canonical 2D orientation (and consistent handedness for up/down
      # and mirrored faces), then PROJECT that reference into the face plane
      # rather than use it raw: u = ref - (ref . n) n. Because u and v = n x u
      # are unit-length and orthogonal to the normal, projecting any in-plane
      # geometry onto them preserves true lengths no matter how the face is
      # tilted in 3D.
      #
      # When the normal sits exactly on a world axis the projection is a no-op,
      # so u/v collapse to the same world axes this code used historically and
      # flat / square-to-axis parts export bit-for-bit identically. Only tilted
      # faces change -- from foreshortened onto a world plane (their "shadow")
      # to their true in-plane size. See the earlier bug where a part tilted 75
      # deg exported at 300 * sin(75) instead of 300.
      def self.build_axes_from_normal(normal)
        if normal.z.abs > 0.9
          # Near-horizontal face (normal ~ Z): anchor U to world +X.
          ref = Geom::Vector3d.new(1, 0, 0)
        elsif normal.x.abs > 0.9
          # Face pointing along X: anchor U to world Y (sign keeps handedness).
          ref = normal.x < 0 ? Geom::Vector3d.new(0, -1, 0) : Geom::Vector3d.new(0, 1, 0)
        elsif normal.y.abs > 0.9
          # Face pointing along Y: anchor U to world X (sign keeps handedness).
          ref = normal.y < 0 ? Geom::Vector3d.new(1, 0, 0) : Geom::Vector3d.new(-1, 0, 0)
        else
          # Arbitrary orientation: no world axis is close, so the cross-product
          # frame is already fully in-plane and dimensionally correct. Keep it
          # unchanged so parts in this range (~26-64 deg tilt) export exactly as
          # they did before.
          ref = Geom::Vector3d.new(0, 0, 1)
          u = ref.cross(normal)
          u.normalize!
          v = normal.cross(u)
          v.normalize!
          return [u, v]
        end

        # Axis-aligned branch: project the anchor into the face plane so the
        # axes stay in-plane for tilted faces, then complete a right-handed
        # in-plane frame with v = n x u. When the normal sits exactly on the
        # axis the projection is a no-op and u/v match the historical world
        # axes, so flat / square parts are unchanged.
        dot = ref.x * normal.x + ref.y * normal.y + ref.z * normal.z
        u = Geom::Vector3d.new(
          ref.x - dot * normal.x,
          ref.y - dot * normal.y,
          ref.z - dot * normal.z
        )
        u.normalize!
        v = normal.cross(u)
        v.normalize!

        [u, v]
      end

      # Project a 3D point to 2D using the given origin and axes.
      def self.project_point(point3d, origin, u_axis, v_axis)
        dx = point3d.x - origin.x
        dy = point3d.y - origin.y
        dz = point3d.z - origin.z

        u = dx * u_axis.x + dy * u_axis.y + dz * u_axis.z
        v = dx * v_axis.x + dy * v_axis.y + dz * v_axis.z

        [u, v]
      end

      # Extract a single loop into an ExportContour. All vertex positions are
      # transformed to world space before projection so that scale, mirror, and
      # rotation of the containing instance are baked into the 2D output. Arc
      # radii are derived from the projected 2D points rather than a separate
      # scale factor, so they're correct regardless of how scale is expressed
      # in the transformation matrix.
      def self.extract_loop(loop, origin, u_axis, v_axis, world_transform = Geom::Transformation.new)
        edges = loop.edges
        return nil if edges.empty?

        items = edges.map { |e| { edge: e, reversed: e.reversed_in?(loop.face) } }
        extract_edge_items(items, origin, u_axis, v_axis, world_transform)
      end

      # The body of extract_loop, over a ring of items in loop order: each
      # { edge:, reversed: } (reversed: the ring runs the edge end to start),
      # or { line: [start_2d, end_2d] } for a stretch of an edge already
      # projected (what's left of an edge cut short when merging a footprint).
      def self.extract_edge_items(edges, origin, u_axis, v_axis, world_transform = Geom::Transformation.new)
        curve_of = lambda { |item| item[:edge] ? item[:edge].curve : nil }

        # loop.edges can start anywhere in the ring, including mid-arc. If it
        # does, one arc run gets split across the array seam and exports as
        # two arcs — and the seam fragment can be a single edge, whose sweep
        # direction is then numerically ambiguous. Rotate the array so it
        # starts at a run boundary. (A loop that is entirely one curve — a
        # full circle — walks k to 0 and is left untouched.)
        if edges.length > 1
          first_curve = curve_of.call(edges.first)
          if first_curve.is_a?(Sketchup::ArcCurve) && curve_of.call(edges.last) == first_curve
            k = edges.length - 1
            k -= 1 while k > 0 && curve_of.call(edges[k - 1]) == first_curve
            edges = edges[k..-1] + edges[0...k] if k > 0
          end
        end

        segments = []
        i = 0

        while i < edges.length
          item = edges[i]
          edge = item[:edge]
          curve = curve_of.call(item)

          if item[:line]
            segments << LineSeg.new(item[:line][0], item[:line][1])
            i += 1
          elsif curve.is_a?(Sketchup::ArcCurve)
            # Collect consecutive edges of this arc
            arc_edges = [edge]
            j = i + 1
            while j < edges.length && curve_of.call(edges[j]) == curve
              arc_edges << edges[j][:edge]
              j += 1
            end

            # Endpoints of the run this loop actually holds. Decided purely
            # from geometry below — the curve's stored angles are never
            # consulted, because a circle split by other geometry can leave a
            # partial run whose curve still reports 2π, and hand-edited or
            # imported circles can report angles that don't span 2π at all.
            first_edge = arc_edges.first
            last_edge = arc_edges.last
            reversed = item[:reversed]

            start_vertex = reversed ? first_edge.end : first_edge.start
            end_vertex = reversed ? last_edge.start : last_edge.end
            start_pt = start_vertex.position
            end_pt = end_vertex.position

            # A full circle is a run that comes back to the vertex it started
            # from, or that is the whole loop. Decided by topology, not by
            # how close the ends are: a sliver left over from a big
            # construction circle trimmed to the outline has ends a fraction
            # of a millimetre apart, and exporting it as the whole circle cut
            # that circle into the outline (GcodeAPI#128).
            closed = start_vertex == end_vertex || arc_edges.length == edges.length

            start_world = world_transform * start_pt
            end_world = world_transform * end_pt
            center_world = world_transform * curve.center

            start_2d = project_point(start_world, origin, u_axis, v_axis)
            end_2d = project_point(end_world, origin, u_axis, v_axis)
            center_2d = project_point(center_world, origin, u_axis, v_axis)

            # Radius = 2D distance from projected center to projected start.
            radius_2d = Math.sqrt(
              (start_2d[0] - center_2d[0])**2 + (start_2d[1] - center_2d[1])**2
            )

            chord = Math.sqrt(
              (end_2d[0] - start_2d[0])**2 + (end_2d[1] - start_2d[1])**2
            )

            if closed
              # Emitting it as an ArcSeg would produce a degenerate
              # zero-chord arc that renders as nothing downstream.
              segments << CircleSeg.new(center_2d, radius_2d)
            elsif chord < 1e-4
              # Open, but too short to carry an arc direction: a straight
              # step keeps the outline connected.
              segments << LineSeg.new(start_2d, end_2d)
            else
              # Partial arc.
              # Sample a midpoint on the actual arc to determine sweep
              # direction. Sampled in world space so a mirrored instance
              # correctly flips the computed sweep flag.
              if arc_edges.length == 1
                # A lone edge's chord midpoint lies ON the chord, so it can't
                # tell the two sides apart — the flags would be decided by
                # floating-point noise. One edge spans a single segment of
                # the polygonized curve, always a minor arc bulging away
                # from the center, so build the on-arc midpoint from the
                # projected center instead.
                fx = (start_2d[0] + end_2d[0]) / 2.0 - center_2d[0]
                fy = (start_2d[1] + end_2d[1]) / 2.0 - center_2d[1]
                flen = Math.sqrt(fx * fx + fy * fy)
                if flen > 1e-9
                  mid_2d = [center_2d[0] + fx / flen * radius_2d,
                            center_2d[1] + fy / flen * radius_2d]
                else
                  # Chord passes through the center — a one-edge semicircle.
                  # Both sides are congruent; pick the chord's perpendicular.
                  clen = chord > 1e-12 ? chord : 1.0
                  mid_2d = [center_2d[0] - (end_2d[1] - start_2d[1]) / clen * radius_2d,
                            center_2d[1] + (end_2d[0] - start_2d[0]) / clen * radius_2d]
                end
              else
                mid_edge = arc_edges[arc_edges.length / 2]
                mid_pt_3d = Geom::Point3d.linear_combination(
                  0.5, mid_edge.start.position, 0.5, mid_edge.end.position
                )
                mid_world = world_transform * mid_pt_3d
                mid_2d = project_point(mid_world, origin, u_axis, v_axis)
              end

              clockwise, large_arc = compute_arc_flags(
                start_2d, end_2d, mid_2d, center_2d
              )

              segments << ArcSeg.new(start_2d, end_2d, center_2d, radius_2d, clockwise, large_arc)
            end

            i = j
          else
            # Straight edge or non-arc curve edge
            reversed = item[:reversed]
            start_pt = reversed ? edge.end.position : edge.start.position
            end_pt = reversed ? edge.start.position : edge.end.position

            start_world = world_transform * start_pt
            end_world = world_transform * end_pt

            start_2d = project_point(start_world, origin, u_axis, v_axis)
            end_2d = project_point(end_world, origin, u_axis, v_axis)

            segments << LineSeg.new(start_2d, end_2d)
            i += 1
          end
        end

        return nil if segments.empty?
        ExportContour.new(segments, true, true)
      end

      # Outline and through-holes of a part with pockets on both faces:
      # contours, the outline first. face_dicts are the faces seen from the
      # bed (bed-level faces and underside pocket floors); merged, their
      # outer boundary is the outline and their holes the real through-holes.
      # Raises NotASheetPart when they don't merge into one clean region
      # (walls that aren't square to the sheet).
      def self.footprint_contours(face_dicts, origin, u_axis, v_axis, world_transform)
        tiles = face_dicts.map do |fd|
          fd[:face].loops.map do |loop|
            pieces = loop.edges.map do |edge|
              reversed = edge.reversed_in?(loop.face)
              s = reversed ? edge.end.position : edge.start.position
              e = reversed ? edge.start.position : edge.end.position
              {
                a: project_point(world_transform * s, origin, u_axis, v_axis),
                b: project_point(world_transform * e, origin, u_axis, v_axis),
                ref: [edge, reversed]
              }
            end
            [loop.outer?, pieces]
          end
        end

        begin
          loops = TwoSided.footprint_loops(tiles, FOOTPRINT_TOL)
        rescue TwoSided::FootprintError
          raise NotASheetPart, TwoSided::SLOPED_TWO_SIDED
        end

        loops.each_with_index.map do |lp, i|
          items = lp.map do |pc|
            if pc[:whole]
              edge, reversed = pc[:ref]
              { edge: edge, reversed: pc[:forward] ? reversed : !reversed }
            else
              { line: pc[:forward] ? [pc[:a], pc[:b]] : [pc[:b], pc[:a]] }
            end
          end
          contour = extract_edge_items(items, origin, u_axis, v_axis, world_transform)
          contour.segments = merge_collinear_lines(contour.segments, FOOTPRINT_TOL)
          contour.is_outer = (i == 0)
          contour
        end
      end

      # Join consecutive straight segments that continue in one line: the
      # merged faces' edges meet end to end along the outline.
      def self.merge_collinear_lines(segments, tol)
        joinable = lambda do |s, t|
          next false unless s.is_a?(LineSeg) && t.is_a?(LineSeg)
          ux = s.end_pt[0] - s.start_pt[0]
          uy = s.end_pt[1] - s.start_pt[1]
          vx = t.end_pt[0] - t.start_pt[0]
          vy = t.end_pt[1] - t.start_pt[1]
          lu = Math.sqrt(ux * ux + uy * uy)
          lv = Math.sqrt(vx * vx + vy * vy)
          ux * vx + uy * vy > 0 && (ux * vy - uy * vx).abs / (lu + lv) < tol
        end
        out = []
        segments.each do |seg|
          if !out.empty? && joinable.call(out.last, seg)
            out[-1] = LineSeg.new(out.last.start_pt, seg.end_pt)
          else
            out << seg
          end
        end
        while out.length > 2 && joinable.call(out.last, out.first)
          out[0] = LineSeg.new(out.last.start_pt, out.first.end_pt)
          out.pop
        end
        out
      end

      # Compute SVG arc sweep and large-arc flags using a 2D midpoint sample.
      # mid_2d is an actual point on the arc, projected to 2D; center_2d is
      # the projected arc center. Both flags are derived purely from the
      # projected geometry, never from ArcCurve angles — a curve's stored
      # angles can describe more of the circle than this loop actually uses.
      def self.compute_arc_flags(start_2d, end_2d, mid_2d, center_2d)
        dx_se = end_2d[0] - start_2d[0]
        dy_se = end_2d[1] - start_2d[1]
        dx_sm = mid_2d[0] - start_2d[0]
        dy_sm = mid_2d[1] - start_2d[1]

        # Orientation of start -> mid -> end. Three ordered points on a circle
        # give the travel direction regardless of how much of the circle the
        # arc spans, so this test must NOT be inverted for large arcs.
        cross = dx_se * dy_sm - dy_se * dx_sm
        clockwise = cross < 0

        # Large arc iff the center lies on the same side of the chord as the
        # sampled midpoint (the major arc wraps around the center's side).
        # For semicircles the center sits on the chord; the two candidate
        # arcs are mirror images and either flag draws the right one, so
        # treat near-zero as false.
        dx_sc = center_2d[0] - start_2d[0]
        dy_sc = center_2d[1] - start_2d[1]
        cross_c = dx_se * dy_sc - dy_se * dx_sc

        chord = Math.sqrt(dx_se * dx_se + dy_se * dy_se)
        center_dist = chord > 1e-12 ? cross_c.abs / chord : 0.0
        large_arc = center_dist > 1e-6 && (cross > 0) == (cross_c > 0)

        [clockwise, large_arc]
      end

      # Does this inner loop of a pocket floor enclose an island (material
      # rising above the floor) rather than a deeper feature (material cut
      # away below it)? Decided by walking the side walls attached to the
      # loop's edges: any wall vertex above the floor level means an island.
      # up_vector must point from the pocket floor toward the machining top,
      # in world space; comparisons run on world-transformed positions.
      def self.island_loop?(loop, pocket_face, up_vector, world_transform)
        level = nil
        loop.edges.each do |edge|
          if level.nil?
            p = world_transform * edge.start.position
            level = p.x * up_vector.x + p.y * up_vector.y + p.z * up_vector.z
          end
          edge.faces.each do |wall|
            next if wall == pocket_face
            wall.vertices.each do |vertex|
              wp = world_transform * vertex.position
              h = wp.x * up_vector.x + wp.y * up_vector.y + wp.z * up_vector.z
              return true if h > level + 0.0001
            end
          end
        end
        false
      end

      def self.circle_loop?(contour)
        segs = contour.segments
        return true if segs.length == 1 && segs[0].is_a?(CircleSeg)

        if segs.length == 2 && segs.all? { |s| s.is_a?(ArcSeg) }
          c1, c2 = segs
          dist = Math.sqrt((c1.center[0] - c2.center[0])**2 + (c1.center[1] - c2.center[1])**2)
          return dist < 0.001 && (c1.radius - c2.radius).abs < 0.001
        end

        false
      end

      private

      def self.collect_solids(entity, results, parent_transform, ancestor_pids)
        return unless entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)

        world_transform = parent_transform * entity.transformation

        if entity.manifold?
          results << {
            entity:         entity,
            transform:      world_transform,
            ancestor_pids:  ancestor_pids
          }
        else
          child_ancestors = ancestor_pids + [entity.persistent_id]
          entity.definition.entities.each do |child|
            collect_solids(child, results, world_transform, child_ancestors)
          end
        end
      end

      def self.collect_non_solids(entity, results, parent_transform)
        return unless entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)

        world_transform = parent_transform * entity.transformation
        return if entity.manifold?

        child_containers = entity.definition.entities.select do |e|
          e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance)
        end

        if child_containers.empty?
          results << { entity: entity, transform: world_transform }
        else
          child_containers.each do |child|
            collect_non_solids(child, results, world_transform)
          end
        end
      end

      def self.group_faces_by_normal(planar_faces)
        groups = []

        planar_faces.each do |face_info|
          n = face_info[:normal]
          matched = groups.find do |g|
            gn = g[:normal]
            dot = n[0] * gn[0] + n[1] * gn[1] + n[2] * gn[2]
            dot.abs > 0.9999
          end

          if matched
            matched[:faces] << face_info
            matched[:total_area] += face_info[:area]
          else
            groups << {
              normal: n,
              faces:  [face_info],
              total_area: face_info[:area]
            }
          end
        end

        groups
      end

      def self.group_by_level(faces, key, tolerance)
        levels = {}

        faces.each do |f|
          val = f[key]
          matched_key = levels.keys.find { |k| (k - val).abs < tolerance }
          if matched_key
            levels[matched_key] << f
          else
            levels[val] = [f]
          end
        end

        levels.sort_by { |k, _| k }
      end

      def self.flat_result(sheet_faces, sheet_normal)
        profile_face_info = sheet_faces.max_by { |f| f[:area] }
        {
          profile_face:       profile_face_info[:face],
          profile_normal:     profile_face_info[:normal],
          profile_origin:     profile_face_info[:origin],
          through_hole_faces: sheet_faces,
          thickness:          0.0,
          pocket_faces:       [],
          underside_faces:    [],
          sheet_normal:       sheet_normal
        }
      end

    end
  end
end
