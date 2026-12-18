# frozen_string_literal: true

class Redis
  module Commands
    module Streams
      # Returns the stream information each subcommand.
      #
      # @example stream
      #   redis.xinfo(:stream, 'mystream')
      # @example groups
      #   redis.xinfo(:groups, 'mystream')
      # @example consumers
      #   redis.xinfo(:consumers, 'mystream', 'mygroup')
      #
      # @param subcommand [String] e.g. `stream` `groups` `consumers`
      # @param key        [String] the stream key
      # @param group      [String] the consumer group name, required if subcommand is `consumers`
      #
      # @return [Hash]        information of the stream if subcommand is `stream`
      # @return [Array<Hash>] information of the consumer groups if subcommand is `groups`
      # @return [Array<Hash>] information of the consumers if subcommand is `consumers`
      def xinfo(subcommand, key, group = nil)
        args = [:xinfo, subcommand, key, group].compact
        block = case subcommand.to_s.downcase
        when 'stream'              then Hashify
        when 'groups', 'consumers' then proc { |r| r.map(&Hashify) }
        end

        send_command(args, &block)
      end

      # Add new entry to the stream.
      #
      # @example Without options
      #   redis.xadd('mystream', { f1: 'v1', f2: 'v2' })
      # @example With options
      #   redis.xadd('mystream', { f1: 'v1', f2: 'v2' }, id: '0-1', maxlen: 1000, approximate: true, nomkstream: true)
      # @example Idempotent production (Redis 8.6)
      #   redis.xadd('mystream', { f1: 'v1' }, idmp: ['producer-1', 'msg-42'])
      #   redis.xadd('mystream', { f1: 'v1' }, idmpauto: 'producer-1')
      #
      # @param key   [String] the stream key
      # @param entry [Hash]   one or multiple field-value pairs
      # @param opts  [Hash]   several options for `XADD` command
      #
      # @option opts [String]  :id          the entry id, default value is `*`, it means auto generation
      # @option opts [Integer] :maxlen      max length of entries to keep
      # @option opts [Integer] :minid       min id of entries to keep
      # @option opts [Boolean] :approximate whether to add `~` modifier of maxlen/minid or not
      # @option opts [Integer] :limit       maximum count of entries to be evicted, requires approximate trimming
      # @option opts [Boolean] :nomkstream  whether to add NOMKSTREAM, default is not to add
      # @option opts [Symbol, String] :policy (Redis 8.2) how trimming (`:maxlen`/`:minid`)
      #   handles consumer group PEL references to the evicted entries: `:keepref` (the
      #   server's default) keeps them, `:delref` also removes them, `:acked` only evicts
      #   entries already acknowledged by every consumer group. No effect without trimming.
      # @option opts [Array(String, String)] :idmp (Redis 8.6) `[producer_id, idempotent_id]` for
      #   idempotent production: resending the same pair returns the original entry's id instead
      #   of appending a duplicate. Retention is configured per stream with {#xcfgset}.
      # @option opts [String] :idmpauto (Redis 8.6) producer id; the server derives the idempotent
      #   id from the entry's field-value pairs. Mutually exclusive with `:idmp`.
      #
      # @return [String] the entry id
      def xadd(key, entry, approximate: nil, maxlen: nil, minid: nil, limit: nil, nomkstream: nil, id: '*', policy: nil,
               idmp: nil, idmpauto: nil)
        args = [:xadd, key]
        args << 'NOMKSTREAM' if nomkstream
        args << xstream_ref_policy_token(policy) if policy
        if idmp
          raise ArgumentError, "can't supply both idmp and idmpauto" if idmpauto

          pid, iid = idmp
          raise ArgumentError, "idmp must be [producer_id, idempotent_id]" if pid.nil? || iid.nil?

          args << 'IDMP' << pid << iid
        elsif idmpauto
          args << 'IDMPAUTO' << idmpauto
        end
        if maxlen
          raise ArgumentError, "can't supply both maxlen and minid" if minid

          args << "MAXLEN"
          args << "~" if approximate
          args << maxlen
        elsif minid
          args << "MINID"
          args << "~" if approximate
          args << minid
        end
        args.concat(['LIMIT', limit]) if limit
        args << id
        args.concat(entry.flatten)
        send_command(args)
      end

      # Trims older entries of the stream if needed.
      #
      # @example Without options
      #   redis.xtrim('mystream', 1000)
      # @example With options
      #   redis.xtrim('mystream', 1000, approximate: true)
      # @example With strategy
      #   redis.xtrim('mystream', '1-0', strategy: 'MINID')
      #
      # @overload xtrim(key, maxlen, strategy: 'MAXLEN', approximate: true)
      #   @param key         [String]  the stream key
      #   @param maxlen      [Integer] max length of entries
      #   @param strategy    [String]  the limit strategy, must be MAXLEN
      #   @param approximate [Boolean] whether to add `~` modifier of maxlen or not
      #   @param limit       [Integer] maximum count of entries to be evicted
      # @overload xtrim(key, minid, strategy: 'MINID', approximate: true)
      #   @param key         [String]  the stream key
      #   @param minid       [String]  minimum id of entries
      #   @param strategy    [String]  the limit strategy, must be MINID
      #   @param approximate [Boolean] whether to add `~` modifier of minid or not
      #   @param limit       [Integer] maximum count of entries to be evicted
      #   @param policy      [Symbol, String] (Redis 8.2) how trimming handles consumer group
      #     PEL references to the evicted entries: `:keepref` (the server's default) keeps
      #     them, `:delref` also removes them, `:acked` only evicts entries already
      #     acknowledged by every consumer group
      #
      # @return [Integer] the number of entries actually deleted
      def xtrim(key, len_or_id, strategy: 'MAXLEN', approximate: false, limit: nil, policy: nil)
        strategy = strategy.to_s.upcase

        args = [:xtrim, key, strategy]
        args << '~' if approximate
        args << len_or_id
        args.concat(['LIMIT', limit]) if limit
        args << xstream_ref_policy_token(policy) if policy
        send_command(args)
      end

      # Delete entries by entry ids.
      #
      # @example With splatted entry ids
      #   redis.xdel('mystream', '0-1', '0-2')
      # @example With arrayed entry ids
      #   redis.xdel('mystream', ['0-1', '0-2'])
      #
      # @param key [String]        the stream key
      # @param ids [Array<String>] one or multiple entry ids
      #
      # @return [Integer] the number of entries actually deleted
      def xdel(key, *ids)
        args = [:xdel, key].concat(ids.flatten)
        send_command(args)
      end

      # Delete entries by entry ids, with control over consumer group PEL references. XDELEX
      # is an extension of XDEL.
      #
      # @example With splatted entry ids, keeping consumer group references (the default)
      #   redis.xdelex('mystream', '0-1', '0-2')
      # @example With arrayed entry ids
      #   redis.xdelex('mystream', ['0-1', '0-2'])
      # @example Also drop dangling consumer group references
      #   redis.xdelex('mystream', '0-1', delref: true)
      # @example Only delete entries acknowledged by every consumer group
      #   redis.xdelex('mystream', '0-1', acked: true)
      #
      # @param key [String]        the stream key
      # @param ids [Array<String>] one or multiple entry ids
      # @param keepref [Boolean] delete the entries but keep existing consumer group PEL
      #   references (the server's default). Mutually exclusive with `:delref` and `:acked`.
      # @param delref [Boolean] delete the entries and remove all consumer group PEL references
      #   to them, including dangling ones. Mutually exclusive with `:keepref` and `:acked`.
      # @param acked [Boolean] only delete entries already acknowledged by every consumer group.
      #   Mutually exclusive with `:keepref` and `:delref`.
      #
      # @return [Array<Integer>] one entry per requested id, in order: `-1` if the key or that
      #   id does not exist, `1` if the entry was deleted, `2` if it was not deleted because
      #   references still exist (`:acked`) or the stream has no consumer groups
      def xdelex(key, *ids, keepref: nil, delref: nil, acked: nil)
        if [keepref, delref, acked].count { |option| option } > 1
          raise ArgumentError, "keepref, delref, and acked are mutually exclusive"
        end

        ids = ids.flatten
        args = [:xdelex, key]
        args << "KEEPREF" if keepref
        args << "DELREF" if delref
        args << "ACKED" if acked
        args.concat(["IDS", ids.size, *ids])

        send_command(args)
      end

      # Fetches entries of the stream in ascending order.
      #
      # @example Without options
      #   redis.xrange('mystream')
      # @example With a specific start
      #   redis.xrange('mystream', '0-1')
      # @example With a specific start and end
      #   redis.xrange('mystream', '0-1', '0-3')
      # @example With count options
      #   redis.xrange('mystream', count: 10)
      #
      # @param key [String]  the stream key
      # @param start [String]  first entry id of range, default value is `-`
      # @param end [String]  last entry id of range, default value is `+`
      # @param count [Integer] the number of entries as limit
      #
      # @return [Array<Array<String, Hash>>] the ids and entries pairs
      def xrange(key, start = '-', range_end = '+', count: nil)
        args = [:xrange, key, start, range_end]
        args.concat(['COUNT', count]) if count
        send_command(args, &HashifyStreamEntries)
      end

      # Fetches entries of the stream in descending order.
      #
      # @example Without options
      #   redis.xrevrange('mystream')
      # @example With a specific end
      #   redis.xrevrange('mystream', '0-3')
      # @example With a specific end and start
      #   redis.xrevrange('mystream', '0-3', '0-1')
      # @example With count options
      #   redis.xrevrange('mystream', count: 10)
      #
      # @param key [String]  the stream key
      # @param end [String]  first entry id of range, default value is `+`
      # @param start [String]  last entry id of range, default value is `-`
      # @params count [Integer] the number of entries as limit
      #
      # @return [Array<Array<String, Hash>>] the ids and entries pairs
      def xrevrange(key, range_end = '+', start = '-', count: nil)
        args = [:xrevrange, key, range_end, start]
        args.concat(['COUNT', count]) if count
        send_command(args, &HashifyStreamEntries)
      end

      # Returns the number of entries inside a stream.
      #
      # @example With key
      #   redis.xlen('mystream')
      #
      # @param key [String] the stream key
      #
      # @return [Integer] the number of entries
      def xlen(key)
        send_command([:xlen, key])
      end

      # Fetches entries from one or multiple streams. Optionally blocking.
      #
      # @example With a key
      #   redis.xread('mystream', '0-0')
      # @example With multiple keys
      #   redis.xread(%w[mystream1 mystream2], %w[0-0 0-0])
      # @example With count option
      #   redis.xread('mystream', '0-0', count: 2)
      # @example With max_count option
      #   redis.xread(%w[mystream1 mystream2], %w[0-0 0-0], max_count: 10)
      # @example With block option
      #   redis.xread('mystream', '$', block: 1000)
      #
      # @param keys      [Array<String>] one or multiple stream keys
      # @param ids       [Array<String>] one or multiple entry ids
      # @param count     [Integer]       the number of entries as limit per stream
      # @param max_count [Integer]       the total number of entries as limit across all streams
      #   combined, must be greater than or equal to `count` when both are given (Redis 8.10+).
      #   Defaults to unlimited.
      # @param max_size  [Integer]       soft cap on the total reply size in bytes across all
      #   streams combined, measured on the serialized server reply including protocol overhead;
      #   a single oversized first entry can still be returned (Redis 8.10+). Defaults to unlimited.
      # @param block     [Integer]       the number of milliseconds as blocking timeout
      #
      # @return [Hash{String => Hash{String => Hash}}] the entries
      def xread(keys, ids, count: nil, max_count: nil, max_size: nil, block: nil)
        args = [:xread]
        args << 'COUNT' << count if count
        args << 'MAXCOUNT' << Integer(max_count) if max_count
        args << 'MAXSIZE' << Integer(max_size) if max_size
        args << 'BLOCK' << block.to_i if block
        _xread(args, keys, ids, block)
      end

      # Manages the consumer group of the stream.
      #
      # @example With `create` subcommand
      #   redis.xgroup(:create, 'mystream', 'mygroup', '$')
      # @example With `setid` subcommand
      #   redis.xgroup(:setid, 'mystream', 'mygroup', '$')
      # @example With `destroy` subcommand
      #   redis.xgroup(:destroy, 'mystream', 'mygroup')
      # @example With `delconsumer` subcommand
      #   redis.xgroup(:delconsumer, 'mystream', 'mygroup', 'consumer1')
      # @example With `create` subcommand and the group's entries-read counter (Redis 7.0)
      #   redis.xgroup(:create, 'mystream', 'mygroup', '$', mkstream: true, entriesread: 10)
      #
      # @param subcommand     [String] `create` `setid` `destroy` `delconsumer` `createconsumer`
      # @param key            [String] the stream key
      # @param group          [String] the consumer group name
      # @param id_or_consumer [String]
      #   * the entry id or `$`, required if subcommand is `create` or `setid`
      #   * the consumer name, required if subcommand is `delconsumer` or `createconsumer`
      # @param mkstream    [Boolean] (`create`) create an empty stream automatically if it does not exist
      # @param entriesread [Integer] (`create`, `setid`) the number of entries the group has read, used by
      #   the server to compute the group's lag (Redis 7.0)
      #
      # @return [String] `OK` if subcommand is `create` or `setid`
      # @return [Integer] effected count if subcommand is `destroy`, `delconsumer` or `createconsumer`
      def xgroup(subcommand, key, group, id_or_consumer = nil, mkstream: false, entriesread: nil)
        args = [:xgroup, subcommand, key, group, id_or_consumer].compact
        args << 'MKSTREAM' if mkstream
        args << 'ENTRIESREAD' << Integer(entriesread) if entriesread
        send_command(args)
      end

      # Set the last entry id of the stream, and optionally its entries-added counter and
      # maximal deleted entry id.
      #
      # @example Set the last id
      #   redis.xsetid('mystream', '1526919030474-55')
      # @example Also set the counters used for lag tracking (Redis 7.0)
      #   redis.xsetid('mystream', '1526919030474-55', entriesadded: 100, maxdeletedid: '1526919030474-10')
      #
      # @param key          [String]  the stream key
      # @param id           [String]  the new last entry id, must not be smaller than the current one
      # @param entriesadded [Integer] the number of entries added to the stream over its lifetime (Redis 7.0)
      # @param maxdeletedid [String]  the maximal entry id that was deleted from the stream (Redis 7.0)
      #
      # @return [String] `OK`
      def xsetid(key, id, entriesadded: nil, maxdeletedid: nil)
        args = [:xsetid, key, id]
        args << 'ENTRIESADDED' << Integer(entriesadded) if entriesadded
        args << 'MAXDELETEDID' << maxdeletedid if maxdeletedid
        send_command(args)
      end

      # Configures idempotent-producer (IDMP) tracking for an existing stream (Redis 8.6).
      # Changing either value clears the stream's tracked producer/idempotent-id pairs.
      #
      # @example
      #   redis.xcfgset('mystream', duration: 300, maxsize: 1000)
      #
      # @param key      [String]  the stream key, must exist
      # @param duration [Integer] seconds an idempotent id is retained (1..86400, server default 100)
      # @param maxsize  [Integer] most recent idempotent ids kept per producer (1..10000, server default 100)
      #
      # @return [String] `OK`
      def xcfgset(key, duration: nil, maxsize: nil)
        raise ArgumentError, "supply duration and/or maxsize" if duration.nil? && maxsize.nil?

        args = [:xcfgset, key]
        args << 'IDMP-DURATION' << Integer(duration) if duration
        args << 'IDMP-MAXSIZE' << Integer(maxsize) if maxsize
        send_command(args)
      end

      # Fetches a subset of the entries from one or multiple streams related with the consumer group.
      # Optionally blocking.
      #
      # @example With a key
      #   redis.xreadgroup('mygroup', 'consumer1', 'mystream', '>')
      # @example With multiple keys
      #   redis.xreadgroup('mygroup', 'consumer1', %w[mystream1 mystream2], %w[> >])
      # @example With count option
      #   redis.xreadgroup('mygroup', 'consumer1', 'mystream', '>', count: 2)
      # @example With block option
      #   redis.xreadgroup('mygroup', 'consumer1', 'mystream', '>', block: 1000)
      # @example With noack option
      #   redis.xreadgroup('mygroup', 'consumer1', 'mystream', '>', noack: true)
      # @example Also claim entries pending for over a minute on other consumers (Redis 8.4+)
      #   redis.xreadgroup('mygroup', 'consumer1', 'mystream', '>', claim: 60_000)
      #   # => { 'mystream' => [['0-1', { 'f' => 'v' }, 75_000, 2], ['0-2', { 'f' => 'v' }, 0, 0]] }
      #
      # @param group    [String]        the consumer group name
      # @param consumer [String]        the consumer name
      # @param keys     [Array<String>] one or multiple stream keys
      # @param ids      [Array<String>] one or multiple entry ids
      # @param opts     [Hash]          several options for `XREADGROUP` command
      #
      # @option opts [Integer] :count the number of entries as limit per stream
      # @option opts [Integer] :max_count the total number of entries as limit across all streams
      #   combined, must be greater than or equal to `count` when both are given (Redis 8.10+).
      #   Defaults to unlimited.
      # @option opts [Integer] :max_size soft cap on the total reply size in bytes across all
      #   streams combined, measured on the serialized server reply including protocol overhead;
      #   a single oversized first entry can still be returned (Redis 8.10+). Defaults to unlimited.
      # @option opts [Integer] :block the number of milliseconds as blocking timeout
      # @option opts [Integer] :claim before reading new entries, also claim entries pending for at
      #   least this many milliseconds on any consumer of the group (Redis 8.4+). Only applies to
      #   `>` ids. Claimed entries come first, and every entry carries two extra elements, the
      #   idle time in milliseconds and the prior delivery count (both `0` for new entries), so
      #   each entry is `[id, fields, idle, deliveries]` instead of `[id, fields]`. `NOACK` does
      #   not apply to claimed entries.
      # @option opts [Boolean] :noack whether message loss is acceptable or not
      #
      # @return [Hash{String => Array<Array>}] the entries per stream, each `[id, fields]`
      def xreadgroup(group, consumer, keys, ids, count: nil, max_count: nil, max_size: nil, block: nil, claim: nil,
                     noack: nil)
        args = [:xreadgroup, 'GROUP', group, consumer]
        args << 'COUNT' << count if count
        args << 'MAXCOUNT' << Integer(max_count) if max_count
        args << 'MAXSIZE' << Integer(max_size) if max_size
        args << 'BLOCK' << block.to_i if block
        args << 'CLAIM' << Integer(claim) if claim
        args << 'NOACK' if noack
        _xread(args, keys, ids, block)
      end

      # Removes one or multiple entries from the pending entries list of a stream consumer group.
      #
      # @example With a entry id
      #   redis.xack('mystream', 'mygroup', '1526569495631-0')
      # @example With splatted entry ids
      #   redis.xack('mystream', 'mygroup', '0-1', '0-2')
      # @example With arrayed entry ids
      #   redis.xack('mystream', 'mygroup', %w[0-1 0-2])
      #
      # @param key   [String]        the stream key
      # @param group [String]        the consumer group name
      # @param ids   [Array<String>] one or multiple entry ids
      #
      # @return [Integer] the number of entries successfully acknowledged
      def xack(key, group, *ids)
        args = [:xack, key, group].concat(ids.flatten)
        send_command(args)
      end

      # Acknowledges and conditionally deletes one or more entries for a stream consumer
      # group, in a single atomic operation. XACKDEL combines XACK and XDELEX.
      #
      # @example With splatted entry ids, keeping consumer group references (the default)
      #   redis.xackdel('mystream', 'mygroup', '0-1', '0-2')
      # @example With arrayed entry ids
      #   redis.xackdel('mystream', 'mygroup', ['0-1', '0-2'])
      # @example Also drop dangling consumer group references
      #   redis.xackdel('mystream', 'mygroup', '0-1', delref: true)
      # @example Only delete entries acknowledged by every consumer group
      #   redis.xackdel('mystream', 'mygroup', '0-1', acked: true)
      #
      # @param key   [String]        the stream key
      # @param group [String]        the consumer group name
      # @param ids   [Array<String>] one or multiple entry ids
      # @param keepref [Boolean] acknowledge and delete the entries but keep existing consumer
      #   group PEL references (the server's default). Mutually exclusive with `:delref` and
      #   `:acked`.
      # @param delref [Boolean] acknowledge and delete the entries and remove all consumer
      #   group PEL references to them, including dangling ones. Mutually exclusive with
      #   `:keepref` and `:acked`.
      # @param acked [Boolean] acknowledge the entries but only delete those already
      #   acknowledged by every consumer group. Mutually exclusive with `:keepref` and
      #   `:delref`.
      #
      # @return [Array<Integer>] one entry per requested id, in order: `-1` if the key or that
      #   id does not exist, `1` if the entry was acknowledged and deleted, `2` if it was
      #   acknowledged but not deleted because references still exist (`:acked`)
      def xackdel(key, group, *ids, keepref: nil, delref: nil, acked: nil)
        if [keepref, delref, acked].count { |option| option } > 1
          raise ArgumentError, "keepref, delref, and acked are mutually exclusive"
        end

        ids = ids.flatten
        args = [:xackdel, key, group]
        args << "KEEPREF" if keepref
        args << "DELREF" if delref
        args << "ACKED" if acked
        args.concat(["IDS", ids.size, *ids])

        send_command(args)
      end

      # Releases pending entries back to the consumer group's Pending Entries
      # List without acknowledging them. Released entries become unowned, are
      # placed at the head of the PEL and are immediately available for
      # re-delivery via `xreadgroup` CLAIM, `xclaim` or `xautoclaim`,
      # bypassing the usual idle-timeout delay.
      #
      # @example Let another consumer retry two entries
      #   redis.xnack('mystream', 'mygroup', 'FAIL', '0-1', '0-2')
      # @example Graceful shutdown with arrayed entry ids
      #   redis.xnack('mystream', 'mygroup', :silent, %w[0-1 0-2])
      # @example Mark a poison message as permanently failed
      #   redis.xnack('mystream', 'mygroup', 'FATAL', '0-1')
      #
      # @param key   [String]         the stream key
      # @param group [String]         the consumer group name
      # @param mode  [String, Symbol] how the entry's delivery counter is
      #   adjusted: `SILENT` decrements it by one (the delivery "didn't
      #   count"), `FAIL` keeps it unchanged, `FATAL` sets it to the maximum,
      #   marking the entry permanently failed
      # @param ids   [Array<String>]  one or multiple entry ids
      # @param retrycount [Integer]   set the delivery counter to an explicit
      #   value, overriding the mode adjustment (internal, rarely needed)
      # @param force [Boolean]        create unowned PEL entries for ids that
      #   are not currently pending; each must exist in the stream (internal,
      #   rarely needed)
      #
      # @return [Integer] the number of entries released back to the group
      #   PEL; ids that are not pending are ignored and not counted
      def xnack(key, group, mode, *ids, retrycount: nil, force: nil)
        mode = mode.to_s.upcase
        raise ArgumentError, "mode must be SILENT, FAIL or FATAL" unless %w[SILENT FAIL FATAL].include?(mode)

        ids = ids.flatten
        args = [:xnack, key, group, mode, "IDS", ids.size].concat(ids)
        args << "RETRYCOUNT" << Integer(retrycount) if retrycount
        args << "FORCE" if force
        send_command(args)
      end

      # Changes the ownership of pending stream entries, as if they had just been delivered to `consumer`.
      #
      # A claim rewrites the entries' Pending Entries List (PEL) attributes instead of filtering on them:
      # the idle time is reset to 0 and the delivery counter is incremented. Only `min_idle_time` filters.
      # That reset is what makes a positive `min_idle_time` behave like a lock: a claimed entry is idle
      # for 0ms, so a rival claiming with the same positive threshold gets nothing back. It is not a lock
      # when `min_idle_time` is 0, because then the check is skipped and every caller succeeds.
      #
      # Entries that are not pending in the group are skipped silently, and so are entries that were
      # deleted from the stream (those are also dropped from the PEL on Redis 7.0+). The reply can
      # therefore be shorter than `ids`, or empty.
      #
      # @example With splatted entry ids
      #   redis.xclaim('mystream', 'mygroup', 'consumer1', 3600000, '0-1', '0-2')
      # @example With arrayed entry ids
      #   redis.xclaim('mystream', 'mygroup', 'consumer1', 3600000, %w[0-1 0-2])
      # @example Claim every pending entry, however recently it was delivered
      #   redis.xclaim('mystream', 'mygroup', 'consumer1', 0, %w[0-1 0-2])
      # @example Keep an hour of idle time on the claimed entries instead of resetting it
      #   redis.xclaim('mystream', 'mygroup', 'consumer1', 3600000, %w[0-1 0-2], idle: 3600000)
      # @example Record an absolute Unix time as the last delivery
      #   redis.xclaim('mystream', 'mygroup', 'consumer1', 3600000, %w[0-1 0-2], time: 1542866959000)
      # @example Pin the delivery counter instead of incrementing it
      #   redis.xclaim('mystream', 'mygroup', 'consumer1', 3600000, %w[0-1 0-2], retrycount: 10)
      # @example Claim entries that no consumer has read yet
      #   redis.xclaim('mystream', 'mygroup', 'consumer1', 3600000, %w[0-1 0-2], force: true)
      # @example Get the claimed ids back without incrementing the delivery counter
      #   redis.xclaim('mystream', 'mygroup', 'consumer1', 3600000, %w[0-1 0-2], justid: true)
      #
      # @param key           [String]        the stream key
      # @param group         [String]        the consumer group name
      # @param consumer      [String]        the consumer that takes ownership
      # @param min_idle_time [Integer]       the only filter: claim an entry only if it has been idle for
      #   at least this many milliseconds. `0` disables the check and claims every entry in `ids` that is
      #   still pending; a negative value is treated as `0`
      # @param ids           [Array<String>] one or multiple entry ids
      # @param opts          [Hash]          several options for the `XCLAIM` command. Apart from `:justid`
      #   they overwrite the claimed entries' PEL attributes rather than select which entries are claimed,
      #   and exist mainly so the AOF file and replicas can replay a claim exactly; application code
      #   usually needs nothing beyond `min_idle_time` and `:justid`
      #
      # @option opts [Integer] :idle       the idle time in milliseconds to record on the claimed entries,
      #   that is the write side of `min_idle_time` rather than a second filter: `min_idle_time` decides
      #   which entries are claimed, `:idle` decides what their idle time is afterwards. Omitting it
      #   records 0, as does an out-of-range value (one that would place the last delivery before the
      #   Unix epoch or in the future)
      # @option opts [Integer] :time       same as `:idle`, including the out-of-range handling, but as an
      #   absolute Unix time in milliseconds. Given both, `:time` wins because the client always sends
      #   `IDLE` before `TIME`
      # @option opts [Integer] :retrycount the delivery counter to record on the claimed entries, instead of
      #   incrementing it. `0` resets the counter
      # @option opts [Boolean] :force      also claim ids that are not in the group PEL yet, creating their
      #   pending entries from scratch. The id must still exist in the stream, and `min_idle_time` is
      #   ignored for entries created this way
      # @option opts [Boolean] :justid     return only the claimed ids and skip the delivery counter's
      #   automatic increment. An explicit `:retrycount` still overwrites the counter, and the entries are
      #   still claimed - their idle time is still reset unless `:idle` or `:time` says otherwise
      #
      # @return [Hash{String => Hash}] the entries successfully claimed, keyed by entry id
      # @return [Array<String>]        the entry ids successfully claimed if justid option is `true`
      #
      # See the [Redis Server XCLAIM documentation](https://redis.io/docs/latest/commands/xclaim/) for details.
      def xclaim(key, group, consumer, min_idle_time, *ids, **opts)
        args = [:xclaim, key, group, consumer, min_idle_time].concat(ids.flatten)
        args.concat(['IDLE',       opts[:idle].to_i])  if opts[:idle]
        args.concat(['TIME',       opts[:time].to_i])  if opts[:time]
        args.concat(['RETRYCOUNT', opts[:retrycount]]) if opts[:retrycount]
        args << 'FORCE'                                if opts[:force]
        args << 'JUSTID'                               if opts[:justid]
        blk = opts[:justid] ? Noop : HashifyStreamEntries
        send_command(args, &blk)
      end

      # Transfers ownership of pending stream entries that match the specified criteria.
      #
      # @example Claim next pending message stuck > 5 minutes  and mark as retry
      #   redis.xautoclaim('mystream', 'mygroup', 'consumer1', 3600000, '0-0')
      # @example Claim 50 next pending messages stuck > 5 minutes  and mark as retry
      #   redis.xautoclaim('mystream', 'mygroup', 'consumer1', 3600000, '0-0', count: 50)
      # @example Claim next pending message stuck > 5 minutes and don't mark as retry
      #   redis.xautoclaim('mystream', 'mygroup', 'consumer1', 3600000, '0-0', justid: true)
      # @example Claim next pending message after this id stuck > 5 minutes  and mark as retry
      #   redis.xautoclaim('mystream', 'mygroup', 'consumer1', 3600000, '1641321233-0')
      #
      # @param key           [String]        the stream key
      # @param group         [String]        the consumer group name
      # @param consumer      [String]        the consumer name
      # @param min_idle_time [Integer]       the number of milliseconds
      # @param start         [String]        entry id to start scanning from or 0-0 for everything
      # @param count         [Integer]       number of messages to claim (default 100)
      # @param justid        [Boolean]       whether to fetch just an array of entry ids or not.
      #                                      Does not increment retry count when true
      #
      # @return [Hash] with the keys
      #   * `'next'`    [String] the entry id to pass as `start` on the next call, `0-0` when done
      #   * `'entries'` [Array<[String, Hash]>] the claimed entries as `[id, fields]` pairs, or just
      #     the ids when `justid` is `true`
      #   * `'deleted'` [Array<String>] ids that were deleted from the stream and dropped from the
      #     PEL (Redis 7.0); always `[]` on Redis 6.2
      def xautoclaim(key, group, consumer, min_idle_time, start, count: nil, justid: false)
        args = [:xautoclaim, key, group, consumer, min_idle_time, start]
        if count
          args << 'COUNT' << count.to_s
        end
        args << 'JUSTID' if justid
        blk = justid ? HashifyStreamAutoclaimJustId : HashifyStreamAutoclaim
        send_command(args, &blk)
      end

      # Fetches not acknowledging pending entries
      #
      # @example With key and group
      #   redis.xpending('mystream', 'mygroup')
      # @example With range options
      #   redis.xpending('mystream', 'mygroup', '-', '+', 10)
      # @example With range and idle time options
      #   redis.xpending('mystream', 'mygroup', '-', '+', 10, idle: 9000)
      # @example With range and consumer options
      #   redis.xpending('mystream', 'mygroup', '-', '+', 10, 'consumer1')
      #
      # @param key      [String]  the stream key
      # @param group    [String]  the consumer group name
      # @param start    [String]  start first entry id of range
      # @param end      [String]  end   last entry id of range
      # @param count    [Integer] count the number of entries as limit
      # @param consumer [String]  the consumer name
      #
      # @option opts [Integer] :idle       pending message minimum idle time in milliseconds
      #
      # @return [Hash]        the summary of pending entries
      # @return [Array<Hash>] the pending entries details if options were specified
      def xpending(key, group, *args, idle: nil)
        command_args = [:xpending, key, group]
        command_args << 'IDLE' << Integer(idle) if idle
        case args.size
        when 0, 3, 4
          command_args.concat(args)
        else
          raise ArgumentError, "wrong number of arguments (given #{args.size + 2}, expected 2, 5 or 6)"
        end

        summary_needed = args.empty?
        blk = summary_needed ? HashifyStreamPendings : HashifyStreamPendingDetails
        send_command(command_args, &blk)
      end

      private

      def xstream_ref_policy_token(policy)
        token = policy.to_s.upcase
        unless %w[KEEPREF DELREF ACKED].include?(token)
          raise ArgumentError, "policy must be :keepref, :delref, or :acked"
        end

        token
      end

      def _xread(args, keys, ids, blocking_timeout_msec)
        keys = keys.is_a?(Array) ? keys : [keys]
        ids = ids.is_a?(Array) ? ids : [ids]
        args << 'STREAMS'
        args.concat(keys)
        args.concat(ids)

        if blocking_timeout_msec.nil?
          send_command(args, &HashifyStreams)
        elsif blocking_timeout_msec.to_f.zero?
          send_blocking_command(args, 0, &HashifyStreams)
        else
          send_blocking_command(args, blocking_timeout_msec.to_f / 1_000, &HashifyStreams)
        end
      end
    end
  end
end
