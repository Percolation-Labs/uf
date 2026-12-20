class Uf < Formula
  desc "Build typed OCaml functions into CLI, HTTP, MCP and gRPC interfaces"
  homepage "https://github.com/Percolation-Labs/uf"
  url "https://github.com/Percolation-Labs/uf.git",
      revision: "9e797a689eb5a298e06041227feb767854024ba7"
  version "0.5.0"
  revision 1

  depends_on "opam"
  depends_on "ocaml" => :build
  depends_on "protobuf"

  def install
    system "ocamlopt", "-I", "+unix", "-c", "cli/bootstrap.ml", "-o", "bootstrap.cmx"
    system "ocamlopt", "-I", "+unix", "unix.cmxa", "bootstrap.cmx", "-o", "uf"
    libexec.install "uf", "cli", "runtime", "examples", "readme.md", "report.html", "design.md"
    bin.install_symlink libexec/"uf"
  end

  def caveats
    "With an active opam switch, run uf setup once. Then run uf init hello."
  end

  test do
    assert_match "uf 0.5.0", shell_output("#{bin}/uf --version")
    assert_match "uf run", shell_output("#{bin}/uf run --help")
    system bin/"uf", "init", "demo"
    system bin/"uf", "init", "--orders", "orders"
    assert_path_exists testpath/"orders/checks.json"
    assert_path_exists testpath/"demo/functions.ml"
    assert_match "let%universal", (testpath/"demo/functions.ml").read
  end
end
