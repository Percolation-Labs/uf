class Uf < Formula
  desc "Build typed OCaml functions into HTTP and MCP services"
  homepage "https://github.com/Percolation-Labs/uf"
  url "https://github.com/Percolation-Labs/uf.git",
      revision: "10c7422067ca9a84aa2f86221b00e4a8ba0c80b5"
  version "0.3.0"
  revision 1

  depends_on "opam"
  depends_on "python@3.13"

  def install
    inreplace "uf", "#!/usr/bin/env python3", "#!#{Formula["python@3.13"].opt_bin}/python3.13"
    libexec.install "uf", "runtime", "examples", "readme.md", "report.html"
    bin.install_symlink libexec/"uf"
  end

  def caveats
    "With an active opam switch, run uf setup once. Then run uf init hello."
  end

  test do
    assert_match "uf 0.3.0", shell_output("#{bin}/uf --version")
    system bin/"uf", "init", "demo"
    assert_path_exists testpath/"demo/functions.ml"
    assert_match "let%universal", (testpath/"demo/functions.ml").read
  end
end
