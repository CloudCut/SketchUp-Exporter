module CloudCut
  module Exporter
    # Parts with pockets on both faces: which face goes up, and the outline.
    #
    # Plain Ruby (no SketchUp calls) so the rules can be tested outside
    # SketchUp: ruby tests/run_tests.rb
    #
    # The rule, shared by every CloudCut exporter (see the STEP Converter's
    # analyzer.py):
    # - The face with more pockets (pocket floor faces) faces up toward the
    #   machine. On a tie the face with more pocket floor area wins; on a
    #   full tie the face that's up in the model (+Z, else +Y, else +X) stays
    #   up.
    # - Pockets that open from the other face (the underside, on the bed) are
    #   not cut at all, so no pocket is ever cut from the wrong side or at the
    #   wrong depth. The part is still exported, with a warning saying so.
    # - The outline and through-holes come from the part's footprint seen
    #   from the bed: the bed faces plus the underside pocket floors, merged.
    #   An underside pocket's opening in the bed face is then not a hole, and
    #   an underside dado or rabbet that reaches the edge doesn't notch or
    #   split the outline.
    module TwoSided

      UNDERSIDE = "underside".freeze
      SLOPED_TWO_SIDED = "Has sloped walls and pockets on both faces, so it can't be cut from a sheet".freeze

      class FootprintError < StandardError; end

      # True when the high side (the side the sheet normal points to) faces
      # up: more pockets, then more pocket area, then tie_high.
      def self.machining_top_is_high?(high_count, high_area, low_count, low_area, tie_high)
        return high_count > low_count if high_count != low_count
        return high_area > low_area if (high_area - low_area).abs > 1e-9 * [high_area, low_area, 1.0].max
        tie_high
      end

      # On a full tie, is the high side the one that's up in the model?
      # (+Z first, then +Y, then +X: the order the Fusion exporter uses.)
      def self.high_side_is_up?(normal)
        nx, ny, nz = normal
        return nz > 0 if nz.abs > 0.01
        return ny > 0 if ny.abs > 0.01
        nx > 0
      end

      # { code:, message: } for a part whose `count` underside pockets won't
      # be cut.
      def self.underside_warning(count)
        {
          code: UNDERSIDE,
          message: "Has pockets on both faces. It's laid with the busier face up, " \
                   "so the #{count} #{count == 1 ? 'pocket' : 'pockets'} on the underside won't be cut."
        }
      end

      # Merge faces seen from the bed into one region.
      #
      # tiles: one entry per face (bed faces and underside pocket floors),
      # each an array of loops [is_outer, pieces], where a piece is
      # { a: [x, y], b: [x, y], ref: anything } -- one straight edge, a to b,
      # projected onto the export frame. Seen from below these faces cover
      # the part's footprint without overlapping, so a boundary two of them
      # share (an underside pocket's wall seen end-on) is inside the region
      # and cancels out. What's left is the outline and real through-holes.
      #
      # Returns loops, the outline first: arrays of
      # { a:, b:, ref:, whole:, forward: } in loop order. whole is false for
      # a piece cut short by a shared boundary (only its a..b part remains);
      # forward is false when the loop runs the piece b to a.
      #
      # Raises FootprintError when the result isn't one clean region: walls
      # that aren't square to the sheet leave the faces' edges unmatched,
      # which shows up as an area that doesn't add up.
      def self.footprint_loops(tiles, tol)
        reg = Registry.new(tol)
        pieces = []
        tiles.each do |tile|
          tile.each do |_is_outer, loop_pieces|
            loop_pieces.each do |pc|
              next if dist(pc[:a], pc[:b]) < tol
              reg.add(pc[:a])
              reg.add(pc[:b])
              pieces << pc
            end
          end
        end

        split = []
        pieces.each { |pc| split.concat(split_piece(pc, reg.points, tol)) }

        groups = {}
        order = []
        split.each do |pc|
          i = reg.add(pc[:a])
          j = reg.add(pc[:b])
          key = [[i, j].min, [i, j].max]
          unless groups.key?(key)
            groups[key] = []
            order << key
          end
          groups[key] << pc
        end
        remaining = order.select { |k| groups[k].length.odd? }.map { |k| groups[k].first }

        loops = chain(remaining, reg)
        raise FootprintError, "nothing left after merging" if loops.empty?

        areas = loops.map { |lp| loop_area(lp.map { |pc| pc[:forward] ? [pc[:a], pc[:b]] : [pc[:b], pc[:a]] }).abs }
        order = (0...loops.length).sort_by { |k| -areas[k] }
        loops = order.map { |k| loops[k] }
        areas = order.map { |k| areas[k] }
        region = areas[0] - areas[1..-1].inject(0.0) { |s, a| s + a }

        expected = 0.0
        tiles.each do |tile|
          tile.each do |is_outer, loop_pieces|
            a = loop_area(loop_pieces.map { |pc| [pc[:a], pc[:b]] }).abs
            expected += is_outer ? a : -a
          end
        end
        if (region - expected).abs > 1e-6 * [expected, 1.0].max + tol * tol * 100
          raise FootprintError, format("footprint area %.6f != faces %.6f", region, expected)
        end
        loops
      end

      # Signed area of a closed polygon given as [[a, b], ...] point pairs.
      def self.loop_area(pairs)
        pairs.inject(0.0) { |s, (a, b)| s + (a[0] * b[1] - b[0] * a[1]) / 2.0 }
      end

      def self.dist(p, q)
        Math.sqrt((p[0] - q[0])**2 + (p[1] - q[1])**2)
      end

      # Split a piece at every registered vertex lying inside it.
      def self.split_piece(pc, points, tol)
        a, b = pc[:a], pc[:b]
        dx, dy = b[0] - a[0], b[1] - a[1]
        len = Math.sqrt(dx * dx + dy * dy)
        cuts = []
        points.each do |q|
          t = ((q[0] - a[0]) * dx + (q[1] - a[1]) * dy) / len
          next if t <= tol || t >= len - tol
          off = ((q[0] - a[0]) * dy - (q[1] - a[1]) * dx).abs / len
          cuts << [t, q] if off < tol
        end
        return [pc.merge(whole: true)] if cuts.empty?
        cuts.sort_by!(&:first)
        out = []
        prev = a
        cuts.each do |_t, q|
          out << { a: prev, b: q, ref: pc[:ref], whole: false }
          prev = q
        end
        out << { a: prev, b: b, ref: pc[:ref], whole: false }
        out
      end

      # Join pieces end to end into closed loops.
      def self.chain(pieces, reg)
        ends = pieces.map { |pc| [reg.find(pc[:a]), reg.find(pc[:b])] }
        at = Hash.new { |h, k| h[k] = [] }
        ends.each_with_index do |(i, j), k|
          at[i] << k
          at[j] << k
        end
        at.each do |v, incident|
          raise FootprintError, "open boundary at vertex #{v}" if incident.length.odd?
        end

        used = Array.new(pieces.length, false)
        loops = []
        pieces.each_index do |start|
          next if used[start]
          used[start] = true
          first, current = ends[start]
          lp = [pieces[start].merge(forward: true)]
          until current == first
            nxt = at[current].find { |k| !used[k] }
            raise FootprintError, "boundary does not close" if nxt.nil?
            used[nxt] = true
            i, j = ends[nxt]
            forward = i == current
            lp << pieces[nxt].merge(forward: forward)
            current = forward ? j : i
          end
          loops << lp
        end
        loops
      end

      # Points snapped together within a tolerance, by id.
      class Registry
        attr_reader :points

        def initialize(tol)
          @tol = tol
          @points = []
          @grid = Hash.new { |h, k| h[k] = [] }
        end

        def cell(p)
          [(p[0] / @tol).floor, (p[1] / @tol).floor]
        end

        def find(p)
          cx, cy = cell(p)
          (cx - 1..cx + 1).each do |i|
            (cy - 1..cy + 1).each do |j|
              next unless @grid.key?([i, j])
              @grid[[i, j]].each do |idx|
                return idx if TwoSided.dist(@points[idx], p) < @tol
              end
            end
          end
          nil
        end

        def add(p)
          idx = find(p)
          return idx if idx
          @points << p
          @grid[cell(p)] << @points.length - 1
          @points.length - 1
        end
      end

    end
  end
end
