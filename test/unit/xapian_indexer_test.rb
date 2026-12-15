# frozen_string_literal: true

# Redmine Xapian is a Redmine plugin to allow attachments searches by content.
#
# Xabier Elkano, Karel Pičman <karel.picman@kontron.com>
#
# This file is part of Redmine Xapian plugin.
#
# Redmine Xapian plugin is free software: you can redistribute it and/or modify it under the terms of the GNU General
# Public License as published by the Free Software Foundation, either version 3 of the License, or (at your option) any
# later version.
#
# Redmine Xapian plugin is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even
# the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the GNU General Public License for
# more details.
#
# You should have received a copy of the GNU General Public License along with Redmine Xapian plugin. If not, see
# <https://www.gnu.org/licenses/>.

# extra/xapian_indexer.rb is a script that loads Redmine and starts indexing as soon as it is required, so this test
# does not load it. It takes the source of convert_to_text from the script and evaluates it in a module whose handler
# constants point to a stub script. It needs no Redmine and runs on its own: ruby test/unit/xapian_indexer_test.rb

require 'minitest/autorun'
require 'shellwords'
require 'fileutils'
require 'tmpdir'

# Indexer text conversion test
class XapianIndexerTest < Minitest::Test
  INDEXER = File.expand_path('../../extra/xapian_indexer.rb', __dir__)
  UNZIP_BIN = ['/usr/bin/unzip', '/usr/local/bin/unzip'].find { |f| File.executable?(f) }
  ZIP_BIN = ['/usr/bin/zip', '/usr/local/bin/zip'].find { |f| File.executable?(f) }

  def setup
    @dir = Dir.mktmpdir('xapian_indexer_test')
    @stub = File.join(@dir, 'stub_handler')
    File.write @stub, <<~SH
      #!/bin/sh
      # Prints the arguments it got, then the content of the file given after the options
      echo "args: $*"
      cat "$2"
    SH
    File.chmod 0o755, @stub
    @indexer = Module.new
    @indexer.const_set :FORMAT_HANDLERS, {
      'pdf' => "#{@stub.shellescape} --opt",
      'doc' => "#{@stub.shellescape} --opt",
      'docx' => "#{UNZIP_BIN} -o"
    }
    @indexer.const_set :UNZIP, "#{UNZIP_BIN} -o"
    src = File.read(INDEXER, encoding: 'UTF-8')
    %w[my_log convert_to_text].each do |name|
      start = src.index(/^def #{name}\b/)
      @indexer.module_eval src[start..][/\A.*?^end\n/m], INDEXER, src[0, start].count("\n") + 1
    end
    @indexer.send :module_function, :convert_to_text, :my_log
  end

  def teardown
    FileUtils.rm_rf @dir
  end

  def convert(name, content, type)
    fpath = File.join(@dir, name)
    File.binwrite fpath, content
    Dir.chdir(@dir) { @indexer.convert_to_text(fpath, type, @dir) }
  end

  def assert_nothing_ran
    assert_empty Dir.glob(File.join(@dir, 'pwned*')), 'a file name was run as a shell command'
  end

  def test_pdf_name_with_shell_metacharacters_is_data
    name = 'a;touch${IFS}pwned;.pdf'
    text = convert(name, 'pdf body', 'pdf')
    assert_nothing_ran
    assert_equal "args: --opt #{@dir}/#{name} -\npdf body", text
  end

  def test_other_name_with_shell_metacharacters_is_data
    name = 'b`touch pwned1`$(touch pwned2).doc'
    text = convert(name, 'doc body', 'doc')
    assert_nothing_ran
    assert_equal "args: --opt #{@dir}/#{name}\ndoc body", text
  end

  def test_docx_name_with_shell_metacharacters_is_data
    skip 'unzip or zip not installed' unless UNZIP_BIN && ZIP_BIN

    src = File.join(@dir, 'src')
    FileUtils.mkdir_p File.join(src, 'word')
    File.write File.join(src, 'word', 'document.xml'), '<w:p>docx body</w:p>'
    system ZIP_BIN, '-qr', File.join(@dir, 'doc.zip'), 'word', chdir: src, exception: true
    [
      'c"$(touch${IFS}pwned1)".docx',
      'c`touch${IFS}pwned2`.docx',
      'c;touch${IFS}pwned3;.docx'
    ].each do |name|
      text = convert(name, File.binread(File.join(@dir, 'doc.zip')), 'docx')
      assert_nothing_ran
      assert_equal "<w:p>docx body</w:p>\n", text
    end
  end

  def test_ods_is_not_extracted_into_the_working_dir
    skip 'unzip or zip not installed' unless UNZIP_BIN && ZIP_BIN

    @indexer.const_get(:FORMAT_HANDLERS)['ods'] = "#{UNZIP_BIN} -o"
    src = File.join(@dir, 'src')
    FileUtils.mkdir_p src
    File.write File.join(src, 'content.xml'), '<text:p>ods body</text:p>'
    File.write File.join(src, 'extra.rb'), 'not to be extracted here'
    system ZIP_BIN, '-q', File.join(@dir, 'ods.zip'), 'content.xml', 'extra.rb', chdir: src, exception: true
    text = convert('sheet.ods', File.binread(File.join(@dir, 'ods.zip')), 'ods')
    assert_equal "<text:p>ods body</text:p>\n", text
    refute_path_exists File.join(@dir, 'extra.rb'), 'archive extracted into the working directory'
  end

  def zip_archive(name, files, symlinks = {})
    src = File.join(@dir, "src_#{name}")
    files.merge(symlinks).each_key { |path| FileUtils.mkdir_p File.dirname(File.join(src, path)) }
    files.each { |path, content| File.write File.join(src, path), content }
    symlinks.each { |path, target| File.symlink target, File.join(src, path) }
    zip = File.join(@dir, "#{name}.zip")
    system ZIP_BIN, '-q', '--symlinks', zip, *files.keys, *symlinks.keys, chdir: src, exception: true
    File.binread zip
  end

  def test_symlinked_member_is_not_followed
    skip 'unzip or zip not installed' unless UNZIP_BIN && ZIP_BIN

    marker = File.join(@dir, 'marker.txt')
    File.write marker, 'MARKER_OUTSIDE_THE_ARCHIVE'
    text = convert('link.docx', zip_archive('link', { 'other.xml' => 'x' }, { 'word/document.xml' => marker }), 'docx')
    assert_nil text.index('MARKER_OUTSIDE_THE_ARCHIVE'), 'a symbolic link in the archive was followed'
  end

  def test_archive_members_still_convert
    skip 'unzip or zip not installed' unless UNZIP_BIN && ZIP_BIN

    %w[odt pptx].each { |t| @indexer.const_get(:FORMAT_HANDLERS)[t] = "#{UNZIP_BIN} -o" }
    docx = zip_archive('docx', { 'word/document.xml' => '<w:p>docx body</w:p>', 'word/styles.xml' => 'no' })
    assert_equal "<w:p>docx body</w:p>\n", convert('a.docx', docx, 'docx')
    odt = zip_archive('odt', { 'content.xml' => '<text:p>odt body</text:p>', 'styles.xml' => 'no' })
    assert_equal "<text:p>odt body</text:p>\n", convert('a.odt', odt, 'odt')
    pptx = zip_archive('pptx', { 'ppt/slides/slide2.xml' => '<a:t>two</a:t>',
                                 'ppt/slides/slide1.xml' => '<a:t>one</a:t>',
                                 'ppt/slides/s[1].xml' => '<a:t>three</a:t>', 'ppt/slides/s1.xml' => '<a:t>four</a:t>',
                                 'ppt/slides/_rels/slide1.xml.rels' => 'no', 'ppt/presentation.xml' => 'no' })
    assert_equal "<a:t>four</a:t>\n<a:t>three</a:t>\n<a:t>one</a:t>\n<a:t>two</a:t>\n", convert('a.pptx', pptx, 'pptx')
  end

  def test_broken_archive_leaves_nothing_for_the_next_file
    skip 'unzip or zip not installed' unless UNZIP_BIN && ZIP_BIN

    @indexer.const_get(:FORMAT_HANDLERS)['pptx'] = "#{UNZIP_BIN} -o"
    broken = zip_archive('broken', { 'ppt/slides/slide9.xml' => '<a:t>stale</a:t>' })
    assert_equal '', convert('broken.docx', broken, 'docx')
    pptx = zip_archive('pptx', { 'ppt/slides/slide1.xml' => '<a:t>one</a:t>' })
    assert_equal "<a:t>one</a:t>\n", convert('a.pptx', pptx, 'pptx')
  end

  def test_archive_with_unzip_warning_still_converts
    skip 'unzip or zip not installed' unless UNZIP_BIN && ZIP_BIN

    docx = zip_archive('prefixed', { 'word/document.xml' => '<w:p>docx body</w:p>' })
    assert_equal "<w:p>docx body</w:p>\n", convert('prefixed.docx', "PREFIXED#{docx}", 'docx')
    assert_equal '', convert('missing.docx', zip_archive('missing', { 'other.xml' => 'x' }), 'docx')
  end

  def test_type_without_handler_does_not_raise
    assert_equal '', convert('slides.ppt', 'ppt body', 'ppt,pps')
    assert_equal '', convert('x.unknown', 'body', nil)
  end

  def test_powerpoint_mime_type_has_a_handler
    src = File.read(INDEXER, encoding: 'UTF-8')
    mime = Module.new
    mime.module_eval src[/^MIME_TYPES = \{.*?^\}\.freeze\n/m]
    mime.module_eval src[/^FORMAT_HANDLERS = \{.*?^\}\.freeze\n/m].gsub(/=> [A-Z]+\b/, "=> 'handler'")
    mime::MIME_TYPES.each_value do |type|
      next if type == 'js'

      assert mime::FORMAT_HANDLERS.key?(type), "no handler for #{type}"
    end
  end

  def test_plain_names_still_convert
    assert_equal "args: --opt #{@dir}/report.pdf -\npdf body", convert('report.pdf', 'pdf body', 'pdf')
    assert_equal "args: --opt #{@dir}/old.doc\ndoc body", convert('old.doc', 'doc body', 'doc')
  end
end
