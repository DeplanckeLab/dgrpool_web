require 'csv'

desc '####################### load_bloomington (Bloomington stock numbers of the lines, from BDSC\'s full stock list)'
task load_bloomington: :environment do
  puts 'Executing...'

  ## Input: BDSC's full stock list (all stocks, updated daily by BDSC, ~16 MB), downloaded just before:
  ##   curl -f -A Mozilla/5.0 -o <data_dir>/bloomington.csv https://bdsc.indiana.edu/pdf/bloomington.csv
  ## (-A: BDSC answers curl's default user agent with a 403 HTML page; -f: then fail instead of saving that page.)
  ## (This replaces dgrp_stock2.txt, a hand copy of https://bdsc.indiana.edu/stocks/wt/dgrp.html, which fills its table
  ## from the same BDSC database: genotype 'DGRP-N' or 'RP-N'.)
  ## A row whose genotype is a line name (DGRP-208, RP-0001) gives that line's stock number. Then:
  ##   - a line with no number, or another one, gets BDSC's number;
  ##   - a line BDSC no longer lists loses its number (its page then says "NOT available");
  ##   - a listed line missing from dgrp_lines is created (status 3 = not genotyped, as before).
  ## Then run 'rake load_dgrp_statuses': a line of available_dgrp_lines.txt is only marked available while it has a number.
  ## DRY_RUN=1: report only. More than 100 numbers to clear (a truncated or wrong file?) aborts unless FORCE=1.

  file = Pathname.new(APP_CONFIG[:data_dir]) + 'bloomington.csv'
  download = "curl -f -A Mozilla/5.0 -o #{file} https://bdsc.indiana.edu/pdf/bloomington.csv"
  abort "#{file} not found: #{download}" if !File.exist?(file)
  abort "#{file} is an HTML page (BDSC's 403 error?), not the CSV: #{download}" if File.read(file, 512) =~ /<(!DOCTYPE|html)/i
  dry_run = ENV['DRY_RUN'].present?

  stocks = {} ## line name -> stock number
  CSV.foreach(file, :headers => true, :encoding => 'ISO-8859-1:UTF-8').with_index do |row, i|
    abort "#{file}: no 'Stk #' and 'Genotype' columns, is it BDSC's bloomington.csv?" if i == 0 and !(row.headers.include?('Stk #') and row.headers.include?('Genotype'))
    genotype = row['Genotype'].to_s.strip
    next if genotype !~ /\A(DGRP|RP)-\d+\z/
    name = DgrpLine.normalize_name(genotype)
    stock = row['Stk #'].to_s.strip
    abort "#{file}: invalid stock number '#{stock}' for #{genotype}" if !name or stock !~ /\A\d+\z/
    abort "#{file}: #{name} has several stocks (#{stocks[name]}, #{stock})" if stocks[name] and stocks[name] != stock.to_i
    stocks[name] = stock.to_i
  end
  abort "#{file}: no DGRP/RP stock found" if stocks.empty?
  dup = stocks.values.tally.select{|_, n| n > 1}.keys
  abort "#{file}: stocks listed for several lines: #{dup.join(', ')}" if dup.any?

  lines = DgrpLine.all.index_by(&:name)
  kept, set, changed, cleared = [], [], [], []
  stocks.each do |name, stock|
    line = lines[name]
    next if !line
    if line.bloomington_id == stock then kept << name
    elsif line.bloomington_id.nil? then set << [name, stock]
    else changed << [name, line.bloomington_id, stock]
    end
  end
  lines.each{|name, line| cleared << [name, line.bloomington_id] if line.bloomington_id and !stocks[name]}
  created = stocks.keys.reject{|name| lines[name]}.sort

  puts "#{file}: #{stocks.size} DGRP/RP stocks"
  puts "#{kept.size} numbers kept, #{set.size} set, #{changed.size} changed, #{cleared.size} cleared (no longer at BDSC), #{created.size} lines created"
  set.sort.each{|name, stock| puts "  set     #{name}: #{stock}"}
  changed.sort.each{|name, old, stock| puts "  changed #{name}: #{old} -> #{stock}"}
  cleared.sort.each{|name, old| puts "  cleared #{name}: #{old}"}
  created.each{|name| puts "  created #{name}: #{stocks[name]}"}

  abort "#{cleared.size} numbers to clear: check #{file} (rerun with FORCE=1 if it is right)" if cleared.size > 100 and !ENV['FORCE'].present?
  if dry_run
    puts "DRY_RUN: nothing changed"
    next
  end

  ActiveRecord::Base.transaction do
    set.each{|name, stock| lines[name].update!(:bloomington_id => stock)}
    changed.each{|name, _, stock| lines[name].update!(:bloomington_id => stock)}
    cleared.each{|name, _| lines[name].update!(:bloomington_id => nil)}
    created.each do |name| ## no user_id, like the RP_ lines created in 2026-11 and 2026-12 (dgrp_lines.user_id has a foreign key)
      DgrpLine.create!(:name => name, :bloomington_id => stocks[name], :dgrp_status_id => 3, :nber_studies => 0, :nber_phenotypes => 0)
    end
  end
  puts "Done: now run 'rake load_dgrp_statuses'"
end
