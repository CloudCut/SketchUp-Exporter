# A stand-in for the SketchUp API, just enough to run the geometry extractor
# and JSON builder outside SketchUp.
#
# Builds solids from tests/fixtures/plates.json, a CAD-neutral B-rep dump of
# OpenCASCADE test plates (regenerate with tests/fixtures/dump_brep.py in the
# STEP Converter container). What it mimics:
# - Every face is planar with an outward normal (a SketchUp solid). Curved
#   walls (holes, round pockets) appear as one face each here; the extractor
#   only reads their vertices, through Edge#faces.
# - Circles and arcs are polygons of straight edges sharing one ArcCurve
#   (24 segments per full circle), like SketchUp's.
# - Internal units are inches (the dump is in mm).

require 'json'

module Geom
  class Point3d
    attr_reader :x, :y, :z

    def initialize(x = 0.0, y = 0.0, z = 0.0)
      @x, @y, @z = x.to_f, y.to_f, z.to_f
    end

    def self.linear_combination(w1, p1, w2, p2)
      Point3d.new(w1 * p1.x + w2 * p2.x, w1 * p1.y + w2 * p2.y, w1 * p1.z + w2 * p2.z)
    end

    def to_a
      [x, y, z]
    end
  end

  class Vector3d
    attr_reader :x, :y, :z

    def initialize(x = 0.0, y = 0.0, z = 0.0)
      @x, @y, @z = x.to_f, y.to_f, z.to_f
    end

    def length
      Math.sqrt(x * x + y * y + z * z)
    end

    def normalize!
      l = length
      @x, @y, @z = x / l, y / l, z / l if l > 0
      self
    end

    def normalize
      Vector3d.new(x, y, z).normalize!
    end

    def cross(o)
      Vector3d.new(y * o.z - z * o.y, z * o.x - x * o.z, x * o.y - y * o.x)
    end

    def to_a
      [x, y, z]
    end
  end

  # Column-major 4x4, like SketchUp's Transformation#to_a.
  class Transformation
    def initialize(a = nil)
      @a = a || [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1].map(&:to_f)
    end

    def to_a
      @a.dup
    end

    def *(o)
      a = @a
      if o.is_a?(Geom::Point3d)
        Geom::Point3d.new(a[0] * o.x + a[4] * o.y + a[8] * o.z + a[12],
                          a[1] * o.x + a[5] * o.y + a[9] * o.z + a[13],
                          a[2] * o.x + a[6] * o.y + a[10] * o.z + a[14])
      else
        b = o.to_a
        m = Array.new(16, 0.0)
        4.times do |c|
          4.times do |r|
            m[c * 4 + r] = (0...4).inject(0.0) { |s, k| s + a[k * 4 + r] * b[c * 4 + k] }
          end
        end
        Transformation.new(m)
      end
    end
  end
end

module Sketchup
  class ArcCurve
    attr_reader :center, :radius

    def initialize(center, radius)
      @center, @radius = center, radius
    end
  end

  class Vertex
    attr_reader :position

    def initialize(position)
      @position = position
    end
  end

  class Edge
    attr_reader :start, :end, :curve, :faces

    def initialize(v0, v1, curve)
      @start, @end, @curve = v0, v1, curve
      @faces = []
      @reversed = {}
    end

    def set_reversed(face, reversed)
      @faces << face unless @faces.include?(face)
      @reversed[face] = reversed
    end

    def reversed_in?(face)
      @reversed.fetch(face)
    end
  end

  class Loop
    attr_reader :edges, :face

    def initialize(face, outer, edges)
      @face, @outer, @edges = face, outer, edges
    end

    def outer?
      @outer
    end
  end

  class Face
    attr_reader :normal, :loops, :area

    def initialize(normal, area)
      @normal, @area = normal, area
      @loops = []
    end

    def outer_loop
      @loops.find(&:outer?)
    end

    def vertices
      @loops.flat_map { |l| l.edges.flat_map { |e| [e.start, e.end] } }.uniq
    end
  end
end

module FakeSketchUp
  MM = 1.0 / 25.4
  FIXTURES = File.join(__dir__, "fixtures")

  # One test plate: entities is what Group#definition.entities would hold
  # (here: the planar faces; curved walls hang off the edges only).
  Solid = Struct.new(:name, :entities)

  def self.load_plates
    data = JSON.parse(File.read(File.join(FIXTURES, "plates.json")))
    data.map { |name, d| Solid.new(name, build(d)) }
  end

  def self.build(d)
    vertices = {}
    vertex = lambda do |p|
      key = p.map { |c| (c * 1e6).round }
      vertices[key] ||= Sketchup::Vertex.new(Geom::Point3d.new(p[0] * MM, p[1] * MM, p[2] * MM))
    end

    # Each B-rep edge becomes a chain of straight SketchUp edges.
    chains = {}
    d["edges"].each do |id, e|
      chains[id] =
        if e["type"] == "circle" || e["type"] == "arc"
          polygonize(e, vertex)
        else
          [Sketchup::Edge.new(vertex.call(e["start"]), vertex.call(e["end"]), nil)]
        end
    end

    faces = []
    d["faces"].each do |f|
      n = f["normal"] || [0, 0, 0]
      n = n.map { |c| -c } if f["reversed"]
      face = Sketchup::Face.new(Geom::Vector3d.new(*n), f["area"] * MM * MM)
      f["loops"].each do |lp|
        edges = []
        lp["coedges"].each do |ce|
          chain = chains[ce["edge"].to_s]
          chain = chain.reverse if ce["opposed"]
          chain.each do |edge|
            edge.set_reversed(face, ce["opposed"])
            edges << edge
          end
        end
        face.loops << Sketchup::Loop.new(face, lp["outer"], edges)
      end
      faces << face if f["surface"] == "plane"
    end
    faces
  end

  # 24 segments per full circle; an arc gets its share (at least 2).
  def self.polygonize(e, vertex)
    c, r = e["center"], e["radius"]
    n = e["normal"]
    xa = e["xaxis"]
    ya = [n[1] * xa[2] - n[2] * xa[1], n[2] * xa[0] - n[0] * xa[2], n[0] * xa[1] - n[1] * xa[0]]
    a0, a1 = e["start_angle"], e["end_angle"]
    closed = e["type"] == "circle"
    count = closed ? 24 : [2, (24 * (a1 - a0) / (2 * Math::PI)).ceil].max
    point = lambda do |t|
      [0, 1, 2].map { |i| c[i] + r * (Math.cos(t) * xa[i] + Math.sin(t) * ya[i]) }
    end
    pts = (0..count).map { |k| k == count && closed ? point.call(a0) : point.call(a0 + (a1 - a0) * k / count) }
    pts[0] = e["start"]
    pts[-1] = closed ? e["start"] : e["end"]
    curve = Sketchup::ArcCurve.new(Geom::Point3d.new(c[0] * MM, c[1] * MM, c[2] * MM), r * MM)
    (0...count).map { |k| Sketchup::Edge.new(vertex.call(pts[k]), vertex.call(pts[k + 1]), curve) }
  end
end

# What the extension's other files expect to exist.
module CloudCut
  module Exporter
    EXTENSION = Struct.new(:version).new("test")
  end
end

ROOT = File.expand_path("..", __dir__)

# The data structures from main.rb (which also builds menus, so it isn't
# loaded here).
File.read(File.join(ROOT, "cloudcut_exporter", "main.rb")).scan(/^\s*(\w+ = Struct\.new\(.*\))\s*$/) do |m|
  CloudCut::Exporter.module_eval(m[0])
end

%w[utils two_sided geometry_extractor json_builder].each do |f|
  path = File.join(ROOT, "cloudcut_exporter", "#{f}.rb")
  require path if File.exist?(path)
end
