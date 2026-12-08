# Builds the two-sided test plates as solid groups, for checking the
# "pockets on both faces" rule by hand.
#
# Paste into SketchUp's Ruby Console (Window > Ruby Console), or:
#   load "/path/to/test_two_sided_plates.rb"
# Then select all the plates and run Extensions > CloudCut Exporter >
# Export JSON.
#
# Every plate is 200 x 100 x 18 mm, laid out 150 mm apart along Y. "top"
# pockets open on the top face (z = 18), "bottom" pockets on the bottom face
# (z = 0). Expected export (pocket depths from the face that faces up):
#
#   1 Tie + hole      top 60x60x8, bottom 60x60x5, hole d8 through.
#                     Up: top (tie, the face up in the model wins). Pocket 8 mm;
#                     hole cut through; outline 200x100; 1 underside pocket not
#                     cut, with the warning.
#   2 Flips           top 60x60x8, bottom 30x30x5 and 30x30x3.
#                     Up: bottom (2 pockets beat 1): pockets 5 mm and 3 mm; the
#                     8 mm top pocket not cut, with the warning.
#   3 Bottom dado     top 30x30x8 twice, bottom dado 19 wide x 6 deep, edge to edge.
#                     Up: top. Two 8 mm pockets; outline the full 200x100
#                     rectangle; dado not cut, with the warning.
#   4 One side only   top 60x60x8, hole d8 through. As before: no warning.
#   5 One side, upside down   plate 4 turned over. Must export exactly like 4.

module TwoSidedPlates
  extend self

  W = 200.mm
  H = 100.mm
  T = 18.mm

  def run
    model = Sketchup.active_model
    model.start_operation("Two-sided test plates", true)
    plate("1 Tie + hole", 0) do |g|
      pocket(g, :top, 10, 10, 60, 60, 8)
      pocket(g, :bottom, 120, 10, 60, 60, 5)
      hole(g, 100, 85, 4)
    end
    plate("2 Flips", 1) do |g|
      pocket(g, :top, 10, 10, 60, 60, 8)
      pocket(g, :bottom, 120, 10, 30, 30, 5)
      pocket(g, :bottom, 160, 10, 30, 30, 3)
    end
    plate("3 Bottom dado", 2) do |g|
      pocket(g, :top, 10, 10, 30, 30, 8)
      pocket(g, :top, 50, 10, 30, 30, 8)
      pocket(g, :bottom, 100, 0, 19, 100, 6)
    end
    plate("4 One side only", 3) do |g|
      pocket(g, :top, 10, 10, 60, 60, 8)
      hole(g, 100, 85, 4)
    end
    upside = plate("5 One side, upside down", 4) do |g|
      pocket(g, :top, 10, 10, 60, 60, 8)
      hole(g, 100, 85, 4)
    end
    center = Geom::Point3d.new(W / 2, 4 * 150.mm + H / 2, T / 2)
    upside.transform!(Geom::Transformation.rotation(center, X_AXIS, 180.degrees))
    model.commit_operation

    model.active_entities.grep(Sketchup::Group).each do |g|
      next unless g.name =~ /^\d /
      puts "#{g.name}: #{g.manifold? ? 'solid' : 'NOT SOLID'}"
    end
  end

  def plate(name, row)
    model = Sketchup.active_model
    g = model.active_entities.add_group
    g.name = name
    y0 = row * 150.mm
    face = g.entities.add_face([0, y0, 0], [W, y0, 0], [W, y0 + H, 0], [0, y0 + H, 0])
    face.reverse! if face.normal.z < 0
    face.pushpull(T)
    @y0 = y0
    yield g
    g
  end

  # Draw a w x h rectangle (mm) on the top or bottom face and push it in.
  def pocket(g, side, x, y, w, h, depth)
    z = side == :top ? T : 0
    pts = [[x, y], [x + w, y], [x + w, y + h], [x, y + h]].map { |px, py| [px.mm, @y0 + py.mm, z] }
    face = g.entities.add_face(pts)
    outward_up = side == :top
    face.reverse! if (face.normal.z > 0) != outward_up
    face.pushpull(-depth.mm)
  end

  # A round hole all the way through, from the top.
  def hole(g, x, y, r)
    edges = g.entities.add_circle([x.mm, @y0 + y.mm, T], Z_AXIS, r.mm, 24)
    face = edges.first.faces.min_by(&:area)
    face.reverse! if face.normal.z < 0
    face.pushpull(-T)
  end
end

TwoSidedPlates.run
