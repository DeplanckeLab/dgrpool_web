require 'digest'
require 'set'
require 'zlib'

## Index of one GWAS result file (<job>.glm.*.top_0.001.annot.tsv.gz), so that the GWAS page of a phenotype does not
## have to read and annotate every one of its rows.
##
## The page shows at most 1,000 rows, but it also needs the number of rows, the gene and binding-site menus of the
## filter panel, and, when a filter is set, the number of rows that pass it. Before this class the controller read
## every row of the file, loaded the matching snps, snp_genes and genes, and parsed snps.annots_json for all of them:
## 26 s for the 74,603 rows of S278_8354_F (measured on the site on 2026-12-18).
##
## The result files carry the same annotation columns as dgrp3.annot.txt.gz, the file rake load_annots loads into
## snps.annots_json (columns 9 and 10 here, 3 and 4 there). The index is built from them with the parsing of
## load_annots (Basic.parse_snp_annots) and the (snp, gene) rule of load_snp_genes (Basic.snp_gene_var_types), so it
## answers the same questions as the database did, without reading it.
##
## The index of <file> is <file>.idx.gz, written next to it the first time the file is read (rake gwas_index builds
## them all in advance). It is rebuilt when the result file or the var_types table changes, and the page still works,
## only slower, when the folder cannot be written.
##
## Format (gzipped text; the body is read only when a filter is set):
##   #DGRPOOL-GWAS-INDEX<TAB>1
##   #source<TAB><byte size><TAB><mtime>          of the result file this was built from
##   #var_types<TAB><digest>                      of the names and impacts of the var_types table
##   #rows<TAB><number of data rows>
##   #chroms<TAB>2L<TAB>...                       dictionaries, each one over as many lines as it needs
##   #impacts<TAB>MODIFIER<TAB>...                bit i of the impact mask of a row = impacts[i]
##   #genes<TAB>Ndf<TAB>...
##   #binding_sites<TAB>BDTNP1_TFBS_dl<TAB>...
##   #body
##   <chrom><TAB><position><TAB><genes><TAB><impact mask><TAB><binding sites>   one line per data row, in file order
## where <chrom>, <genes> and <binding sites> are indexes in the dictionaries above (comma-separated for the lists).
class GwasIndex

  FORMAT = 'DGRPOOL-GWAS-INDEX'
  VERSION = '1'
  ## names per dictionary line (a file with 13,571 genes would otherwise write a single 110 kB line)
  NAMES_PER_LINE = 500
  ## number of rows the page displays, and so of row numbers select() returns
  DISPLAYED_ROWS = 1000
  DICTIONARIES = %w[chroms impacts genes binding_sites].freeze

  attr_reader :n_rows, :chroms, :impacts, :genes, :binding_sites, :source, :var_types_digest, :from_cache

  ## index of the result file, read from <file>.idx.gz when it is there and up to date, else built from the file and
  ## written there. h_var_type_impacts: {var_type name => impact}, i.e. the var_types table.
  def self.for(annot_path, h_var_type_impacts, logger = nil)
    annot_path = Pathname.new(annot_path)
    idx_path = index_path(annot_path)
    digest = var_types_digest(h_var_type_impacts)
    stat = annot_path.stat
    if File.exist?(idx_path)
      index = begin
                read(idx_path)
              rescue Zlib::Error, SystemCallError => e ## truncated or unreadable: build it again
                logger.warn("GwasIndex: could not read #{idx_path}: #{e.class}: #{e.message}") if logger
                nil
              end
      return index if index and index.current?(stat, digest)
    end
    index = build(annot_path, h_var_type_impacts, stat, digest)
    index.write(idx_path, logger)
    index
  end

  def self.index_path(annot_path)
    Pathname.new(annot_path.to_s + '.idx.gz')
  end

  def self.var_types_digest(h_var_type_impacts)
    Digest::SHA1.hexdigest(h_var_type_impacts.keys.sort.map{|k| "#{k}=#{h_var_type_impacts[k]}"}.join("\n"))[0, 16]
  end

  ## one pass over the result file: the work the page used to do at every request, now done once per file
  def self.build(annot_path, h_var_type_impacts, stat, digest)
    var_type_names = h_var_type_impacts.keys.to_set
    chroms = {}; impacts = {}; genes = {}; binding_sites = {}
    body = []
    n_lines = 0
    Zlib::GzipReader.open(annot_path) do |gz|
      header = true
      gz.each_line do |l|
        n_lines += 1
        if header
          header = false
          next
        end
        t = l.split("\t", 10)
        annots = Basic.parse_snp_annots(t[8], t[9])
        mask = 0
        gene_ids = Basic.snp_gene_var_types(annots[:transcript_annot], var_type_names).map do |gene_name, var_type_name|
          if (impact = h_var_type_impacts[var_type_name])
            mask |= 1 << (impacts[impact] ||= impacts.size)
          end
          genes[gene_name] ||= genes.size
        end
        bs_ids = Basic.binding_site_names(annots[:binding_site_annot]).map{|name| binding_sites[name] ||= binding_sites.size}
        body.push "#{chroms[t[0]] ||= chroms.size}\t#{t[1]}\t#{gene_ids.join(',')}\t#{mask}\t#{bs_ids.join(',')}"
      end
    end
    ## n_rows is the number of lines of the file less its header, as the page counted them before (so an empty file,
    ## which has no header either, gives -1 and the page says that the GWAS was not run)
    new(:source => {:size => stat.size, :mtime => stat.mtime.to_i}, :var_types_digest => digest, :n_rows => n_lines - 1,
        :chroms => chroms.keys, :impacts => impacts.keys, :genes => genes.keys, :binding_sites => binding_sites.keys,
        :body => body)
  end

  ## header of an index file; its body is read later, and only when a filter is set
  def self.read(idx_path)
    attrs = {:path => idx_path, :from_cache => true}
    names = DICTIONARIES.map{|k| [k, []]}.to_h
    Zlib::GzipReader.open(idx_path) do |gz|
      first = gz.gets.to_s.chomp.split("\t")
      return nil if first[0] != "##{FORMAT}" or first[1] != VERSION
      while (l = gz.gets)
        t = l.chomp.split("\t")
        break if t[0] == '#body'
        case t[0]
        when '#source' then attrs[:source] = {:size => t[1].to_i, :mtime => t[2].to_i}
        when '#var_types' then attrs[:var_types_digest] = t[1]
        when '#rows' then attrs[:n_rows] = t[1].to_i
        else
          key = t[0].to_s.delete_prefix('#')
          return nil if !names.key?(key)
          names[key].concat(t.drop(1))
        end
      end
    end
    return nil if !attrs[:n_rows] or !attrs[:source]
    names.each{|k, v| attrs[k.to_sym] = v}
    new(attrs)
  end

  ## the rows of the result file whose numbers are given (sorted, 0 = first data row), each one split on tabs exactly
  ## as the controller used to split every row of the file
  def self.read_rows(annot_path, row_numbers)
    return [] if row_numbers.empty?
    wanted = row_numbers.to_set
    last = row_numbers.last
    rows = []
    Zlib::GzipReader.open(annot_path) do |gz|
      i = -1 ## the first line is the header
      gz.each_line do |l|
        if i >= 0 and wanted.include?(i)
          rows.push l.split("\t")
          break if i == last
        end
        i += 1
      end
    end
    rows
  end

  def initialize(attrs = {})
    @source = attrs[:source]
    @var_types_digest = attrs[:var_types_digest]
    @n_rows = attrs[:n_rows]
    @chroms = attrs[:chroms] || []
    @impacts = attrs[:impacts] || []
    @genes = attrs[:genes] || []
    @binding_sites = attrs[:binding_sites] || []
    @body = attrs[:body]
    @path = attrs[:path]
    @from_cache = attrs[:from_cache] || false
  end

  def current?(stat, digest)
    @source and @source[:size] == stat.size and @source[:mtime] == stat.mtime.to_i and @var_types_digest == digest
  end

  ## written under a temporary name in the same folder and renamed, so that a half-written index is never read and two
  ## requests building the same one cannot mix their output
  def write(idx_path, logger = nil)
    tmp = Pathname.new(idx_path.to_s + ".#{Process.pid}.#{rand(1 << 32)}.tmp")
    begin
      Zlib::GzipWriter.open(tmp) { |gz| write_to(gz) }
      File.rename(tmp, idx_path)
      @path = idx_path
      true
    rescue SystemCallError, Zlib::Error => e ## e.g. a read-only data folder: the page is built from this index instead
      logger.warn("GwasIndex: could not write #{idx_path}: #{e.class}: #{e.message}") if logger
      begin; File.unlink(tmp); rescue SystemCallError; end
      false
    end
  end

  def write_to(io)
    io.write("##{FORMAT}\t#{VERSION}\n")
    io.write("#source\t#{@source[:size]}\t#{@source[:mtime]}\n")
    io.write("#var_types\t#{@var_types_digest}\n")
    io.write("#rows\t#{@n_rows}\n")
    DICTIONARIES.each do |key|
      names = instance_variable_get("@#{key}")
      io.write("##{key}\n") if names.empty?
      names.each_slice(NAMES_PER_LINE) { |slice| io.write("##{key}\t" + slice.join("\t") + "\n") }
    end
    io.write("#body\n")
    @body.each { |l| io.write(l + "\n") } if @body
  end

  ## numbers of the rows the page keeps, with the filters of the filter panel:
  ##   :gene_name              name of a gene, '' for no filter (the caller checks first that the genes table knows it)
  ##   :impact                 HIGH / MODERATE / LOW / MODIFIER, '' for no filter
  ##   :binding_site           name of a binding site, '' for no filter
  ##   :involved_binding_site  '1' to keep only the variants in a binding site
  ##   :by_pos                 "3L:4000-80000", '' for no filter
  ## Returns [number of rows kept, numbers of the first 1,000 of them]. With no filter set the body is not read.
  def select(filters)
    return [0, []] if @n_rows.to_i <= 0 ## no row at all, or a file without even a header
    return [@n_rows, (0...[@n_rows, DISPLAYED_ROWS].min).to_a] if !filtered?(filters)

    gene_field = dictionary_index(@genes, filters[:gene_name])
    bs_field = dictionary_index(@binding_sites, filters[:binding_site])
    impact_i = (filters[:impact].to_s != '') ? @impacts.index(filters[:impact]) : nil
    impact_mask = (impact_i) ? 1 << impact_i : nil
    involved = (filters[:involved_binding_site].to_s == '1')
    position = parse_position(filters[:by_pos])
    chrom_field = (position) ? dictionary_index(@chroms, position[0]) : nil

    ## a value this file does not use (or a position that cannot be read) keeps no row
    return [0, []] if (filters[:gene_name].to_s != '' and !gene_field) or
                      (filters[:binding_site].to_s != '' and !bs_field) or
                      (filters[:impact].to_s != '' and !impact_mask) or
                      (filters[:by_pos].to_s != '' and !chrom_field)

    kept = 0
    rows = []
    each_body_line do |l, i|
      t = l.split("\t", 5)
      next if chrom_field and (t[0] != chrom_field or t[1].to_i < position[1] or t[1].to_i > position[2])
      next if gene_field and !member?(t[2], gene_field)
      next if impact_mask and (t[3].to_i & impact_mask) == 0
      next if bs_field and !member?(t[4], bs_field)
      next if involved and t[4] == ''
      kept += 1
      rows.push(i) if rows.size < DISPLAYED_ROWS
    end
    [kept, rows]
  end

  def filtered?(filters)
    filters[:gene_name].to_s != '' or filters[:impact].to_s != '' or filters[:binding_site].to_s != '' or
      filters[:involved_binding_site].to_s == '1' or filters[:by_pos].to_s != ''
  end

  private

  ## "3L:4000-80000" -> ["3L", 4000, 80000]; anything else -> nil, and the page then keeps no row
  def parse_position(value)
    return nil if value.to_s == ''
    m = value.to_s.match(/\A([^:]+):(\d+)-(\d+)\z/)
    (m) ? [m[1], m[2].to_i, m[3].to_i] : nil
  end

  def dictionary_index(names, value)
    return nil if value.to_s == ''
    i = names.index(value)
    (i) ? i.to_s : nil
  end

  ## is value one of the comma-separated indexes of field?
  def member?(field, value)
    return false if field == ''
    field == value or field.start_with?(value + ',') or field.end_with?(',' + value) or field.include?(',' + value + ',')
  end

  def each_body_line
    i = 0
    if @body
      @body.each { |l| yield l, i; i += 1 }
    else
      Zlib::GzipReader.open(@path) do |gz|
        body = false
        gz.each_line do |l|
          if body
            yield l.chomp, i
            i += 1
          elsif l.start_with?('#body')
            body = true
          end
        end
      end
    end
  end
end
