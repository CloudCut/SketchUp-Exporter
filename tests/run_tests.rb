# Pockets on both faces: tests that run without SketchUp.
#
#   ruby tests/run_tests.rb
#
# The end-to-end tests run the real geometry_extractor.rb and json_builder.rb
# on fake SketchUp solids (tests/fake_sketchup.rb) built from
# tests/fixtures/plates.json, a B-rep dump of OpenCASCADE test plates. Every
# plate is 200 x 100 x 18 mm. The golden_main_* files are what v1.6.2 (main)
# exported for the one-sided plates; those must not change.

require "minitest/autorun"
require_relative "fake_sketchup"

TS = CloudCut::Exporter::TwoSided
GE = CloudCut::Exporter::GeometryExtractor

class TestSideChoice < Minitest::Test
  def test_more_pockets_wins
    assert TS.machining_top_is_high?(2, 10.0, 1, 99.0, false)
    refute TS.machining_top_is_high?(1, 99.0, 2, 10.0, true)
  end

  def test_tie_on_count_goes_to_area
    assert TS.machining_top_is_high?(1, 36.0, 1, 9.0, false)
    refute TS.machining_top_is_high?(1, 9.0, 1, 36.0, true)
  end

  def test_full_tie_keeps_the_face_that_is_up
    assert TS.machining_top_is_high?(1, 36.0, 1, 36.0, true)
    refute TS.machining_top_is_high?(1, 36.0, 1, 36.0, false)
    assert TS.high_side_is_up?([0, 0, 1])
    refute TS.high_side_is_up?([0, 0, -1])
    assert TS.high_side_is_up?([0, 1, 0])
    refute TS.high_side_is_up?([-1, 0, 0])
  end

  def test_warning_text
    assert_equal({ code: "underside",
                   message: "Has pockets on both faces. It's laid with the busier face up, " \
                            "so the 1 pocket on the underside won't be cut." },
                 TS.underside_warning(1))
    assert_includes TS.underside_warning(2)[:message], "the 2 pockets on the underside"
  end
end

class TestFootprint < Minitest::Test
  TOL = 1e-4

  def rect(x0, y0, x1, y1)
    pts = [[x0, y0], [x1, y0], [x1, y1], [x0, y1]]
    (0...4).map { |k| { a: pts[k], b: pts[(k + 1) % 4], ref: nil } }
  end

  def area(lp)
    TS.loop_area(lp.map { |pc| pc[:forward] ? [pc[:a], pc[:b]] : [pc[:b], pc[:a]] }).abs
  end

  def test_dado_across_the_part_keeps_full_outline
    tiles = [[[true, rect(0, 0, 100, 100)]], [[true, rect(120, 0, 200, 100)]],
             [[true, rect(100, 0, 120, 100)]]]
    loops = TS.footprint_loops(tiles, TOL)
    assert_equal 1, loops.length
    assert_in_delta 20_000.0, area(loops[0]), 1e-6
  end

  def test_underside_pocket_opening_is_not_a_hole
    tiles = [[[true, rect(0, 0, 200, 100)], [false, rect(120, 10, 180, 70)]],
             [[true, rect(120, 10, 180, 70)]]]
    assert_equal 1, TS.footprint_loops(tiles, TOL).length
  end

  def test_through_hole_stays
    tiles = [[[true, rect(0, 0, 200, 100)], [false, rect(120, 10, 180, 70)], [false, rect(90, 80, 95, 85)]],
             [[true, rect(120, 10, 180, 70)]]]
    loops = TS.footprint_loops(tiles, TOL)
    assert_equal 2, loops.length
    assert_in_delta 25.0, area(loops[1]), 1e-9
  end

  def test_partly_shared_edges_are_split
    floor = [[100, 0], [120, 0], [120, 100], [100, 100], [100, 60], [110, 60], [110, 40], [100, 40]]
    floor_pieces = (0...floor.length).map { |k| { a: floor[k], b: floor[(k + 1) % floor.length], ref: nil } }
    tiles = [[[true, rect(0, 0, 100, 100)]], [[true, rect(120, 0, 200, 100)]],
             [[true, floor_pieces]], [[true, rect(100, 40, 110, 60)]]]
    loops = TS.footprint_loops(tiles, TOL)
    assert_equal 1, loops.length
    assert_in_delta 20_000.0, area(loops[0]), 1e-6
  end

  def test_sloped_walls_fail
    tiles = [[[true, rect(0, 0, 200, 100)], [false, rect(120, 10, 180, 70)]],
             [[true, rect(125, 15, 175, 65)]]]
    assert_raises(TS::FootprintError) { TS.footprint_loops(tiles, TOL) }
  end
end

class TestPlates < Minitest::Test
  PLATES = FakeSketchUp.load_plates.map { |s| [s.name, s] }.to_h

  def export(name, unit = "mm")
    ident = Geom::Transformation.new
    c = GE.classify_faces(PLATES[name].entities, ident)
    warnings = GE.part_warnings(c)
    ops = GE.extract_contours(c, ident)
    comp = CloudCut::Exporter::ExportComponent.new(name, "guid-#{name}", ops, nil, warnings)
    CloudCut::Exporter::JsonBuilder.build_json([comp], unit, c[:thickness] * 25.4)
  end

  def summary(name)
    comp = JSON.parse(export(name))["components"][0]
    ops = comp["operations"].map { |op| [op["type"], op["cutDepth"], op["paths"].length, op["circles"].length] }
    [ops, (comp["warnings"] || []).map { |w| w["code"] }]
  end

  def outline_size(name)
    d = JSON.parse(export(name))["components"][0]["operations"][0]["paths"][0]
    v = d.scan(/-?\d+\.?\d*/).map(&:to_f)
    xs = v.each_slice(2).map(&:first)
    ys = v.each_slice(2).map(&:last)
    [xs.max - xs.min, ys.max - ys.min]
  end

  def test_one_pocket_each_side_and_a_hole
    # Tie: the face that's up in the model (+Z) stays up. The 5 mm underside
    # pocket isn't cut, and its opening isn't cut through.
    assert_equal [[["profile", 18.0, 1, 0], ["drill", 18.0, 0, 1], ["pocket", 8.0, 1, 0]], ["underside"]],
                 summary("tie_hole")
  end

  def test_busier_underside_flips_the_part
    assert_equal [[["profile", 18.0, 1, 0], ["pocket", 3.0, 1, 0], ["pocket", 5.0, 1, 0]], ["underside"]],
                 summary("flips")
  end

  def test_underside_dado_keeps_full_outline
    assert_equal [[["profile", 18.0, 1, 0], ["pocket", 8.0, 2, 0]], ["underside"]], summary("dado")
    w, h = outline_size("dado")
    assert_in_delta 200.0, w, 1e-6
    assert_in_delta 100.0, h, 1e-6
  end

  def test_underside_rabbet_keeps_full_outline
    assert_equal [[["profile", 18.0, 1, 0], ["pocket", 8.0, 2, 0]], ["underside"]], summary("rabbet")
    w, h = outline_size("rabbet")
    assert_in_delta 200.0, w, 1e-6
    assert_in_delta 100.0, h, 1e-6
  end

  def test_two_top_one_bottom
    assert_equal [[["profile", 18.0, 1, 0], ["pocket", 6.0, 1, 0], ["pocket", 8.0, 1, 0]], ["underside"]],
                 summary("two_top_one_bottom")
  end

  def test_hole_in_underside_counterbore
    assert_equal [[["profile", 18.0, 1, 0], ["drill", 18.0, 0, 1], ["pocket", 8.0, 2, 0]], ["underside"]],
                 summary("hole_in_underside_pocket")
    drill = JSON.parse(export("hole_in_underside_pocket"))["components"][0]["operations"][1]
    assert_in_delta 5.0, drill["circles"][0]["r"], 1e-3
  end

  def test_stepped_underside_dado
    assert_equal [[["profile", 18.0, 1, 0], ["pocket", 8.0, 3, 0]], ["underside"]], summary("stepped_dado")
  end

  def test_round_pockets_both_sides
    assert_equal [[["profile", 18.0, 1, 0], ["pocket", 8.0, 0, 2]], ["underside"]], summary("round_both")
  end

  def test_rounded_underside_slot
    assert_equal [[["profile", 18.0, 1, 0], ["pocket", 8.0, 2, 0]], ["underside"]], summary("rounded_underside")
  end

  def test_warning_in_json
    comp = JSON.parse(export("stepped_dado"))["components"][0]
    assert_equal [{ "code" => "underside",
                    "message" => "Has pockets on both faces. It's laid with the busier face up, " \
                                 "so the 2 pockets on the underside won't be cut." }],
                 comp["warnings"]
  end

  def test_sloped_two_sided_is_refused
    ident = Geom::Transformation.new
    c = GE.classify_faces(PLATES["sloped_underside"].entities, ident)
    err = assert_raises(GE::NotASheetPart) { GE.extract_contours(c, ident) }
    assert_equal TS::SLOPED_TWO_SIDED, err.message
  end

  def test_one_sided_parts_are_byte_identical_to_main
    %w[one_sided one_sided_upside_down one_sided_standing one_sided_standing_back].each do |name|
      %w[mm in].each do |unit|
        want = File.read(File.join(FakeSketchUp::FIXTURES, "golden_main_#{name}_#{unit}.json"))
        assert_equal want, export(name, unit), "#{name} #{unit}"
        refute_includes export(name, unit), "warnings"
      end
    end
  end
end

# A loop that keeps only a sliver of a big circle (a construction circle
# trimmed back to the outline) must not export that sliver as a whole circle.
# Issue GcodeAPI#128: a 0.36 mm leftover of a 142 mm circle came out as the
# full circle, cut into the outline at both top corners.
class TestCircleRuns < Minitest::Test
  V = Sketchup::Vertex
  P = Geom::Point3d

  def items(edges)
    edges.map { |e| { edge: e, reversed: false } }
  end

  def extract(edges)
    o = P.new(0, 0, 0)
    GE.extract_edge_items(items(edges), o, Geom::Vector3d.new(1, 0, 0), Geom::Vector3d.new(0, 1, 0)).segments
  end

  def on_circle(r, deg)
    t = deg * Math::PI / 180
    V.new(P.new(r * Math.cos(t), r * Math.sin(t), 0))
  end

  def test_sliver_of_a_big_circle_is_not_a_full_circle
    circle = Sketchup::ArcCurve.new(P.new(0, 0, 0), 5.0)
    a = on_circle(5.0, 90.0)
    b = on_circle(5.0, 90.05) # chord 0.0044", far under 0.5% of r
    c = V.new(P.new(-10, 20, 0))
    d = V.new(P.new(10, 20, 0))
    segs = extract([Sketchup::Edge.new(a, b, circle), Sketchup::Edge.new(b, c, nil),
                    Sketchup::Edge.new(c, d, nil), Sketchup::Edge.new(d, a, nil)])
    refute segs.any? { |s| s.is_a?(CloudCut::Exporter::CircleSeg) }, "sliver exported as a full circle"
    assert_equal 4, segs.length
    segs.each_with_index do |s, i|
      prev = segs[i - 1]
      assert_in_delta prev.end_pt[0], s.start_pt[0], 1e-9
      assert_in_delta prev.end_pt[1], s.start_pt[1], 1e-9
    end
  end

  def test_whole_circle_loop_is_a_circle
    circle = Sketchup::ArcCurve.new(P.new(0, 0, 0), 2.0)
    vs = (0...24).map { |k| on_circle(2.0, k * 15.0) }
    segs = extract((0...24).map { |k| Sketchup::Edge.new(vs[k], vs[(k + 1) % 24], circle) })
    assert_equal 1, segs.length
    assert_kind_of CloudCut::Exporter::CircleSeg, segs[0]
    assert_in_delta 2.0, segs[0].radius, 1e-9
  end

  def test_arc_run_through_most_of_a_circle_stays_an_arc
    circle = Sketchup::ArcCurve.new(P.new(0, 0, 0), 2.0)
    vs = (0..23).map { |k| on_circle(2.0, 90.0 + k * 15.0) } # 345 degrees
    edges = (0...23).map { |k| Sketchup::Edge.new(vs[k], vs[k + 1], circle) }
    edges << Sketchup::Edge.new(vs[23], vs[0], nil)
    segs = extract(edges)
    assert_kind_of CloudCut::Exporter::ArcSeg, segs[0]
    assert segs[0].large_arc
    assert_kind_of CloudCut::Exporter::LineSeg, segs[1]
  end
end
