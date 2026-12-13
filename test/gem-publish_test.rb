# gem-publish_test.rb

# Run as a subprocess in a temporary directory holding no gemspec, so whatever it
# is given there's nothing it could build or push.  A file with restrictive
# permissions stands in for the directory's contents, so as a run which got as far
# as building would show by having opened them up.  Where a case does get that far,
# a stand-in gem on the PATH fails every push.

require 'fileutils'
require 'minitest/autorun'
require 'rbconfig'
require 'tmpdir'

# GEM_PUBLISH points the suite at another revision.
TOOL = ENV['GEM_PUBLISH'] || File.expand_path('../bin/gem-publish', __dir__)

describe "gem-publish" do
  before do
    @root = Dir.mktmpdir('gem-publish')
    @file = File.join(@root, 'notes.txt')
    File.write(@file, '')
    File.chmod(0600, @file)
  end

  after do
    FileUtils.remove_entry(@root)
  end

  def run_gem_publish(*arguments, env: {})
    output = IO.popen([env, RbConfig.ruby, TOOL, *arguments], chdir: @root, in: File::NULL, err: [:child, :out], &:read)
    [output, $?.exitstatus]
  end

  def assert_untouched
    _(Dir.children(@root)).must_equal ['notes.txt']
    _(File.stat(@file).mode & 0777).must_equal 0600
  end

  describe "--help" do
    it "prints the usage and exits 0, touching nothing" do
      output, status = run_gem_publish('--help')
      _(status).must_equal 0
      _(output).must_include 'Usage: gem-publish [directory ...]'
      _(output).wont_include 'Nothing built or pushed'
      assert_untouched
    end

    it "is taken as -h too" do
      output, status = run_gem_publish('-h')
      _(status).must_equal 0
      _(output).must_include 'Usage: gem-publish [directory ...]'
      assert_untouched
    end

    it "wins over the directories beside it" do
      output, status = run_gem_publish('.', '--help')
      _(status).must_equal 0
      _(output).must_include 'Usage: gem-publish [directory ...]'
      _(output).wont_include 'No gemspec.'
      assert_untouched
    end
  end

  describe "an unknown switch" do
    it "prints the usage and exits 1, touching nothing" do
      output, status = run_gem_publish('--bogus')
      _(status).must_equal 1
      _(output).must_include 'Unknown switch: --bogus'
      _(output).must_include 'Usage: gem-publish [directory ...]'
      _(output).wont_include 'No such directory.'
      assert_untouched
    end

    it "is refused before the directories beside it are checked" do
      output, status = run_gem_publish('.', '-x')
      _(status).must_equal 1
      _(output).must_include 'Unknown switch: -x'
      _(output).wont_include 'No gemspec.'
      assert_untouched
    end
  end

  describe "a directory" do
    it "reaches the cleanliness check" do
      output, status = run_gem_publish('.')
      _(status).must_equal 1
      _(output).must_include 'Nothing built or pushed.'
      _(output).must_include 'No gemspec.'
      assert_untouched
    end

    it "is the current one where none is named" do
      output, status = run_gem_publish
      _(status).must_equal 1
      _(output).must_include 'No gemspec.'
      assert_untouched
    end

    it "is refused where it doesn't exist" do
      output, status = run_gem_publish('missing')
      _(status).must_equal 1
      _(output).must_include 'No such directory.'
      assert_untouched
    end
  end

  describe "a directory's HEAD" do
    before do
      @repository = File.join(@root, 'example')
      FileUtils.mkdir_p(File.join(@repository, 'lib'))
      @library = File.join(@repository, 'lib', 'example.rb')
      File.write(@library, "")
      File.chmod(0600, @library)
      write_gemspec('example', '0.1.0')
      git('init', '--quiet')
      commit('0.1.0')
      @stand_ins = File.join(@root, 'bin')
      FileUtils.mkdir_p(@stand_ins)
      File.write(File.join(@stand_ins, 'gem'), "#!/bin/sh\necho stand-in gem \"$@\"\nexit 1\n")
      File.chmod(0755, File.join(@stand_ins, 'gem'))
    end

    def git(*arguments)
      environment = {'GIT_CONFIG_GLOBAL' => File::NULL, 'GIT_CONFIG_NOSYSTEM' => '1'}
      options = ['-c', 'user.name=Example', '-c', 'user.email=example@example.com', '-c', 'commit.gpgsign=false', '-c', 'tag.gpgsign=false']
      output = IO.popen([environment, 'git', *options, *arguments], chdir: @repository, err: [:child, :out], &:read)
      raise output unless $?.success?
      output.chomp
    end

    def write_gemspec(name, version)
      File.write(File.join(@repository, "#{name}.gemspec"), <<~GEMSPEC)
        Gem::Specification.new do |spec|
          spec.name = '#{name}'
          spec.version = '#{version}'
          spec.summary = 'An example.'
          spec.authors = ['Example']
          spec.license = 'MIT'
          spec.files = ['lib/example.rb']
        end
      GEMSPEC
    end

    def commit(message)
      git('add', '--all')
      git('commit', '--quiet', '--message', message)
    end

    def tag(version)
      git('tag', '--annotate', "v#{version}", '--message', version)
    end

    def run_in_repository
      run_gem_publish('example', env: {'PATH' => [@stand_ins, ENV['PATH']].join(File::PATH_SEPARATOR)})
    end

    def assert_not_built
      _(Dir.children(@repository).grep(/\.gem$/)).must_be_empty
      _(File.stat(@library).mode & 0777).must_equal 0600
    end

    it "is refused where the version isn't tagged" do
      output, status = run_in_repository
      _(status).must_equal 1
      _(output).must_include 'Nothing built or pushed.'
      _(output).must_include "example\n v0.1.0 isn't a tag."
      _(output).wont_include 'stand-in gem'
      assert_not_built
    end

    it "is refused where the tag is on another commit" do
      tag('0.1.0')
      tagged = git('rev-parse', 'HEAD')
      write_gemspec('example', '0.2.0')
      commit('0.2.0')
      git('tag', '--annotate', 'v0.2.0', '--message', '0.2.0', tagged)
      head = git('rev-parse', 'HEAD')
      output, status = run_in_repository
      _(status).must_equal 1
      _(output).must_include "example\n v0.2.0 is #{tagged[0, 12]}, but HEAD is #{head[0, 12]}."
      _(output).wont_include 'stand-in gem'
      assert_not_built
    end

    it "is refused where the next version is committed on its branch" do
      tag('0.1.0')
      git('checkout', '--quiet', '-b', 'next')
      File.write(@library, "# The next version.\n")
      commit('0.1.0 again')
      output, status = run_in_repository
      _(status).must_equal 1
      _(output).must_include "v0.1.0 is "
      _(output).wont_include 'stand-in gem'
    end

    it "is checked for each version where gemspecs differ" do
      write_gemspec('other', '0.3.0')
      commit('0.3.0')
      tag('0.1.0')
      output, status = run_in_repository
      _(status).must_equal 1
      _(output).must_include "example\n v0.3.0 isn't a tag."
      _(output).wont_include "v0.1.0"
      assert_not_built
    end

    it "goes on to build and push where it is the tagged commit" do
      tag('0.1.0')
      output, status = run_in_repository
      _(output).wont_include 'Nothing built or pushed.'
      _(output).must_include 'stand-in gem push example-0.1.0.gem'
      _(status).must_equal 1
      _(Dir.children(@repository).grep(/\.gem$/)).must_be_empty
    end

    it "goes on where it is detached at the tag" do
      tag('0.1.0')
      write_gemspec('example', '0.2.0')
      commit('0.2.0')
      git('checkout', '--quiet', 'v0.1.0')
      output, status = run_in_repository
      _(output).wont_include 'Nothing built or pushed.'
      _(output).must_include 'stand-in gem push example-0.1.0.gem'
      _(status).must_equal 1
    end
  end
end
