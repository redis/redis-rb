# frozen_string_literal: true

require "redis/hash_ring"

class Redis
  class Distributed
    class CannotDistribute < RuntimeError
      def initialize(command)
        @command = command
      end

      def message
        "#{@command.to_s.upcase} cannot be used in Redis::Distributed because the keys involved need " \
          "to be on the same server or because we cannot guarantee that the operation will be atomic."
      end
    end

    attr_reader :ring

    def initialize(node_configs, options = {})
      @tag = options[:tag] || /^\{(.+?)\}/
      @ring = options[:ring] || HashRing.new
      @node_configs = node_configs.map(&:dup)
      @default_options = options.dup
      # Schemas registered via himport_prepare, replayed to nodes that join the ring later (see
      # #add_node) so ring membership changes don't leave nodes without the fieldsets that
      # key-routed himport_set calls expect. Initialized before the add_node loop below.
      @himport_fieldsets = {}
      node_configs.each { |node_config| add_node(node_config) }
      @subscribed_node = nil
      @watch_key = nil
    end

    def node_for(key)
      key = key_tag(key.to_s) || key.to_s
      raise CannotDistribute, :watch if @watch_key && @watch_key != key

      @ring.get_node(key)
    end

    def nodes
      @ring.nodes
    end

    def add_node(options)
      options = { url: options } if options.is_a?(String)
      options = @default_options.merge(options)
      options.delete(:tag)
      options.delete(:ring)
      node = Redis.new(options)
      # Replay registered fieldsets before the node can receive key-routed himport_set calls:
      # a node joining after a himport_prepare fan-out has neither the server-side fieldset nor
      # a populated registry to self-recover from "no such fieldset".
      @himport_fieldsets.each { |name, fields| node.himport_prepare(name, fields) }
      @ring.add_node node
    end

    # Change the selected database for the current connection.
    def select(db)
      on_each_node :select, db
    end

    # Ping the server.
    def ping
      on_each_node :ping
    end

    # Echo the given string.
    def echo(value)
      on_each_node :echo, value
    end

    # Close the connection.
    def quit
      on_each_node :quit
    end

    def close
      on_each_node :close
    end

    # Asynchronously save the dataset to disk.
    def bgsave
      on_each_node :bgsave
    end

    # Return the number of keys in the selected database.
    def dbsize
      on_each_node :dbsize
    end

    # Remove all keys from all databases.
    def flushall
      on_each_node :flushall
    end

    # Remove all keys from the current database.
    def flushdb
      on_each_node :flushdb
    end

    # Get information and statistics about the server.
    def info(*sections)
      on_each_node :info, *sections
    end

    # Get the UNIX time stamp of the last successful save to disk.
    def lastsave
      on_each_node :lastsave
    end

    # Listen for all requests received by the server in real time.
    def monitor
      raise NotImplementedError
    end

    HOTKEYS_NOT_SUPPORTED = "HOTKEYS commands are not supported on Redis::Distributed: the tracking " \
                            "session is state of a single server. Call them on one node, " \
                            "e.g. distributed.nodes.first.hotkeys_start(...)."
    private_constant :HOTKEYS_NOT_SUPPORTED

    def hotkeys_start(**)
      raise NotImplementedError, HOTKEYS_NOT_SUPPORTED
    end

    def hotkeys_get
      raise NotImplementedError, HOTKEYS_NOT_SUPPORTED
    end

    def hotkeys_stop
      raise NotImplementedError, HOTKEYS_NOT_SUPPORTED
    end

    def hotkeys_reset
      raise NotImplementedError, HOTKEYS_NOT_SUPPORTED
    end

    # Synchronously save the dataset to disk.
    def save
      on_each_node :save
    end

    # Block until each node has fsynced this ring's preceding writes to its AOF and/or its
    # replicas'. Returns one `[local, replicas]` pair per node.
    def waitaof(numlocal, numreplicas, timeout)
      on_each_node :waitaof, numlocal, numreplicas, timeout
    end

    # Get server time: an UNIX timestamp and the elapsed microseconds in the current second.
    def time
      on_each_node :time
    end

    # Remove the expiration from a key.
    def persist(key)
      node_for(key).persist(key)
    end

    # Set a key's time to live in seconds.
    def expire(key, seconds, **kwargs)
      node_for(key).expire(key, seconds, **kwargs)
    end

    # Set the expiration for a key as a UNIX timestamp.
    def expireat(key, unix_time, **kwargs)
      node_for(key).expireat(key, unix_time, **kwargs)
    end

    # Get the expiration for a key as a UNIX timestamp.
    def expiretime(key)
      node_for(key).expiretime(key)
    end

    # Get the time to live (in seconds) for a key.
    def ttl(key)
      node_for(key).ttl(key)
    end

    # Set a key's time to live in milliseconds.
    def pexpire(key, milliseconds, **kwarg)
      node_for(key).pexpire(key, milliseconds, **kwarg)
    end

    # Set the expiration for a key as number of milliseconds from UNIX Epoch.
    def pexpireat(key, ms_unix_time, **kwarg)
      node_for(key).pexpireat(key, ms_unix_time, **kwarg)
    end

    # Get the expiration for a key as number of milliseconds from UNIX Epoch.
    def pexpiretime(key)
      node_for(key).pexpiretime(key)
    end

    # Get the time to live (in milliseconds) for a key.
    def pttl(key)
      node_for(key).pttl(key)
    end

    # Return a serialized version of the value stored at a key.
    def dump(key)
      node_for(key).dump(key)
    end

    # Create a key using the serialized value, previously obtained using DUMP.
    def restore(key, ttl, serialized_value, **options)
      node_for(key).restore(key, ttl, serialized_value, **options)
    end

    # Transfer a key from the connected instance to another instance.
    def migrate(_key, _options)
      raise CannotDistribute, :migrate
    end

    # Delete a key.
    def del(*args)
      args.flatten!(1)
      keys_per_node = args.group_by { |key| node_for(key) }
      keys_per_node.inject(0) do |sum, (node, keys)|
        sum + node.del(*keys)
      end
    end

    # Unlink keys.
    def unlink(*args)
      args.flatten!(1)
      keys_per_node = args.group_by { |key| node_for(key) }
      keys_per_node.inject(0) do |sum, (node, keys)|
        sum + node.unlink(*keys)
      end
    end

    # Determine if a key exists.
    def exists(*args)
      args.flatten!(1)
      keys_per_node = args.group_by { |key| node_for(key) }
      keys_per_node.inject(0) do |sum, (node, keys)|
        sum + node.exists(*keys)
      end
    end

    # Determine if any of the keys exists.
    def exists?(*args)
      args.flatten!(1)
      keys_per_node = args.group_by { |key| node_for(key) }
      keys_per_node.each do |node, keys|
        return true if node.exists?(*keys)
      end
      false
    end

    # Find all keys matching the given pattern.
    def keys(glob = "*")
      on_each_node(:keys, glob).flatten
    end

    # Move a key to another database.
    def move(key, db)
      node_for(key).move(key, db)
    end

    # Copy a value from one key to another.
    def copy(source, destination, **options)
      ensure_same_node(:copy, [source, destination]) do |node|
        node.copy(source, destination, **options)
      end
    end

    # Return a random key from the keyspace.
    def randomkey
      raise CannotDistribute, :randomkey
    end

    # Rename a key.
    def rename(old_name, new_name)
      ensure_same_node(:rename, [old_name, new_name]) do |node|
        node.rename(old_name, new_name)
      end
    end

    # Rename a key, only if the new key does not exist.
    def renamenx(old_name, new_name)
      ensure_same_node(:renamenx, [old_name, new_name]) do |node|
        node.renamenx(old_name, new_name)
      end
    end

    # Sort the elements in a list, set or sorted set.
    def sort(key, **options)
      ensure_same_node(:sort, sort_keys(key, options)) do |node|
        node.sort(key, **options)
      end
    end

    # Sort the elements in a list, set or sorted set without storing the result.
    def sort_ro(key, **options)
      ensure_same_node(:sort_ro, sort_keys(key, options)) do |node|
        node.sort_ro(key, **options)
      end
    end

    # Determine the type stored at key.
    def type(key)
      node_for(key).type(key)
    end

    # Decrement the integer value of a key by one.
    def decr(key)
      node_for(key).decr(key)
    end

    # Decrement the integer value of a key by the given number.
    def decrby(key, decrement)
      node_for(key).decrby(key, decrement)
    end

    # Increment the integer value of a key by one.
    def incr(key)
      node_for(key).incr(key)
    end

    # Increment the integer value of a key by the given integer number.
    def incrby(key, increment)
      node_for(key).incrby(key, increment)
    end

    # Increment the numeric value of a key by the given float number.
    def incrbyfloat(key, increment)
      node_for(key).incrbyfloat(key, increment)
    end

    # Increment the numeric value of a key atomically, with optional bounds
    # and expiration control.
    def increx(key, **options)
      node_for(key).increx(key, **options)
    end

    # Set the string value of a key.
    def set(key, value, **options)
      node_for(key).set(key, value, **options)
    end

    # Set the time to live in seconds of a key.
    def setex(key, ttl, value)
      node_for(key).setex(key, ttl, value)
    end

    # Set the time to live in milliseconds of a key.
    def psetex(key, ttl, value)
      node_for(key).psetex(key, ttl, value)
    end

    # Set the value of a key, only if the key does not exist.
    def setnx(key, value)
      node_for(key).setnx(key, value)
    end

    # Set multiple keys to multiple values.
    def mset(*)
      raise CannotDistribute, :mset
    end

    def mapped_mset(_hash)
      raise CannotDistribute, :mapped_mset
    end

    # Set multiple keys to multiple values, only if none of the keys exist.
    def msetnx(*)
      raise CannotDistribute, :msetnx
    end

    def mapped_msetnx(_hash)
      raise CannotDistribute, :mapped_msetnx
    end

    # Get the value of a key.
    def get(key)
      node_for(key).get(key)
    end

    # Get the value of a key and delete it.
    def getdel(key)
      node_for(key).getdel(key)
    end

    # Get the value of a key and sets its time to live based on options.
    def getex(key, **options)
      node_for(key).getex(key, **options)
    end

    # Delete a key, optionally only if its current value or value digest matches a condition.
    def delex(key, **options)
      node_for(key).delex(key, **options)
    end

    # Compute a digest of the string value stored at a key.
    def digest(key)
      node_for(key).digest(key)
    end

    # Set the JSON value at a path in the document stored under a key.
    def json_set(key, path, value, **options)
      node_for(key).json_set(key, path, value, **options)
    end

    # Get the JSON value(s) at one or more paths in the document stored under a key.
    def json_get(key, *paths, **options)
      node_for(key).json_get(key, *paths, **options)
    end

    # Set one or more JSON values. The keys may live on different nodes and the operation must be
    # atomic, so it cannot be distributed.
    def json_mset(*)
      raise CannotDistribute, :json_mset
    end

    # Get the values at a path from several keys. Keys are grouped by node, queried per node, and
    # reassembled in the original key order.
    def json_mget(*keys, path, **options)
      keys.flatten!(1)
      values = keys.group_by { |key| node_for(key) }.each_with_object({}) do |(node, subkeys), acc|
        node.json_mget(*subkeys, path, **options).each_with_index do |value, i|
          acc[subkeys[i]] = value
        end
      end
      keys.map { |key| values[key] }
    end

    # Delete the JSON value(s) at a path in the document stored under a key.
    def json_del(key, path = nil)
      node_for(key).json_del(key, path)
    end

    # Delete the JSON value(s) at a path in the document stored under a key (alias of json_del).
    def json_forget(key, path = nil)
      node_for(key).json_forget(key, path)
    end

    # Clear the container and numeric JSON value(s) at a path in the document stored under a key.
    def json_clear(key, path = nil)
      node_for(key).json_clear(key, path)
    end

    # Merge a JSON value into the document stored under a key at a path.
    def json_merge(key, path, value, **options)
      node_for(key).json_merge(key, path, value, **options)
    end

    # Append one or more values to the JSON array at a path in the document stored under a key.
    def json_arrappend(key, path, *values, **options)
      node_for(key).json_arrappend(key, path, *values, **options)
    end

    # Return the index of the first occurrence of a scalar in the JSON array at a path.
    def json_arrindex(key, path, value, **options)
      node_for(key).json_arrindex(key, path, value, **options)
    end

    # Insert one or more values into the JSON array at a path in the document stored under a key.
    def json_arrinsert(key, path, index, *values, **options)
      node_for(key).json_arrinsert(key, path, index, *values, **options)
    end

    # Return the length of the JSON array at a path in the document stored under a key.
    def json_arrlen(key, path = nil)
      node_for(key).json_arrlen(key, path)
    end

    # Remove and return an element from the JSON array at a path in the document stored under a key.
    def json_arrpop(key, path = nil, index = nil, **options)
      node_for(key).json_arrpop(key, path, index, **options)
    end

    # Trim the JSON array at a path in the document stored under a key to an inclusive range.
    def json_arrtrim(key, path, start, stop)
      node_for(key).json_arrtrim(key, path, start, stop)
    end

    # Increment the numeric JSON value(s) at a path in the document stored under a key.
    def json_numincrby(key, path, number)
      node_for(key).json_numincrby(key, path, number)
    end

    # Return the type name(s) of the JSON value(s) at a path in the document stored under a key.
    def json_type(key, path = nil)
      node_for(key).json_type(key, path)
    end

    # Return the key names of the JSON object(s) at a path in the document stored under a key.
    def json_objkeys(key, path = nil)
      node_for(key).json_objkeys(key, path)
    end

    # Return the number of keys in the JSON object(s) at a path in the document stored under a key.
    def json_objlen(key, path = nil)
      node_for(key).json_objlen(key, path)
    end

    # Return the length of the JSON string(s) at a path in the document stored under a key.
    def json_strlen(key, path = nil)
      node_for(key).json_strlen(key, path)
    end

    # Append a string to the JSON string(s) at a path in the document stored under a key.
    def json_strappend(key, path, value, **options)
      node_for(key).json_strappend(key, path, value, **options)
    end

    # Toggle the boolean JSON value(s) at a path in the document stored under a key.
    def json_toggle(key, path)
      node_for(key).json_toggle(key, path)
    end

    # Report the size in bytes of the JSON value(s) at a path in the document stored under a key.
    def json_debug_memory(key, path = nil)
      node_for(key).json_debug_memory(key, path)
    end

    # Get the values of all the given keys as an Array.
    def mget(*keys)
      keys.flatten!(1)
      mapped_mget(*keys).values_at(*keys)
    end

    # Get the values of all the given keys as a Hash.
    def mapped_mget(*keys)
      keys.flatten!(1)
      keys.group_by { |k| node_for k }.inject({}) do |results, (node, subkeys)|
        results.merge! node.mapped_mget(*subkeys)
      end
    end

    # Overwrite part of a string at key starting at the specified offset.
    def setrange(key, offset, value)
      node_for(key).setrange(key, offset, value)
    end

    # Get a substring of the string stored at a key.
    def getrange(key, start, stop)
      node_for(key).getrange(key, start, stop)
    end

    # Sets or clears the bit at offset in the string value stored at key.
    def setbit(key, offset, value)
      node_for(key).setbit(key, offset, value)
    end

    # Returns the bit value at offset in the string value stored at key.
    def getbit(key, offset)
      node_for(key).getbit(key, offset)
    end

    # Append a value to a key.
    def append(key, value)
      node_for(key).append(key, value)
    end

    # Count the number of set bits in a range of the string value stored at key.
    def bitcount(key, start = 0, stop = -1, scale: nil)
      node_for(key).bitcount(key, start, stop, scale: scale)
    end

    # Perform a bitwise operation between strings and store the resulting string in a key.
    def bitop(operation, destkey, *keys)
      keys.flatten!(1)
      ensure_same_node(:bitop, [destkey] + keys) do |node|
        node.bitop(operation, destkey, keys)
      end
    end

    # Return the position of the first bit set to 1 or 0 in a string.
    def bitpos(key, bit, start = nil, stop = nil, scale: nil)
      node_for(key).bitpos(key, bit, start, stop, scale: scale)
    end

    # Return the offsets of the set (or clear) bits in a range of the string value stored at key.
    def bitrangeintarray(key, start, stop, scale: nil, limit: nil, zeros: false)
      node_for(key).bitrangeintarray(key, start, stop, scale: scale, limit: limit, zeros: zeros)
    end

    # Set the string value of a key and return its old value.
    def getset(key, value)
      node_for(key).getset(key, value)
    end

    # Get the length of the value stored in a key.
    def strlen(key)
      node_for(key).strlen(key)
    end

    # Find the longest common subsequence of the strings stored at two keys.
    def lcs(key1, key2, **options)
      ensure_same_node(:lcs, [key1, key2]) do |node|
        node.lcs(key1, key2, **options)
      end
    end

    def [](key)
      get(key)
    end

    def []=(key, value)
      set(key, value)
    end

    # Get the length of a list.
    def llen(key)
      node_for(key).llen(key)
    end

    # Remove the first/last element in a list, append/prepend it to another list and return it.
    def lmove(source, destination, where_source, where_destination)
      ensure_same_node(:lmove, [source, destination]) do |node|
        node.lmove(source, destination, where_source, where_destination)
      end
    end

    # Remove multiple elements from the head/tail of a list, append/prepend
    # them to another list and return them.
    def lmovem(source, destination, where_source, where_destination, count: nil, exactly: nil, order: nil)
      ensure_same_node(:lmovem, [source, destination]) do |node|
        node.lmovem(source, destination, where_source, where_destination,
                    count: count, exactly: exactly, order: order)
      end
    end

    # Remove the first/last element in a list and append/prepend it
    # to another list and return it, or block until one is available.
    def blmove(source, destination, where_source, where_destination, timeout: 0)
      ensure_same_node(:lmove, [source, destination]) do |node|
        node.blmove(source, destination, where_source, where_destination, timeout: timeout)
      end
    end

    # Remove multiple elements from the head/tail of a list, append/prepend
    # them to another list and return them; or block until the request can
    # be satisfied or the timeout expires.
    def blmovem(source, destination, where_source, where_destination, timeout: 0, count: nil, exactly: nil,
                order: nil)
      ensure_same_node(:blmovem, [source, destination]) do |node|
        node.blmovem(source, destination, where_source, where_destination,
                     timeout: timeout, count: count, exactly: exactly, order: order)
      end
    end

    # Prepend one or more values to a list.
    def lpush(key, value)
      node_for(key).lpush(key, value)
    end

    # Prepend a value to a list, only if the list exists.
    def lpushx(key, value)
      node_for(key).lpushx(key, value)
    end

    # Append one or more values to a list.
    def rpush(key, value)
      node_for(key).rpush(key, value)
    end

    # Append a value to a list, only if the list exists.
    def rpushx(key, value)
      node_for(key).rpushx(key, value)
    end

    # Remove and get the first elements in a list.
    def lpop(key, count = nil)
      node_for(key).lpop(key, count)
    end

    # Remove and get the last elements in a list.
    def rpop(key, count = nil)
      node_for(key).rpop(key, count)
    end

    # Remove the last element in a list, append it to another list and return
    # it.
    def rpoplpush(source, destination)
      ensure_same_node(:rpoplpush, [source, destination]) do |node|
        node.rpoplpush(source, destination)
      end
    end

    def _bpop(cmd, args)
      timeout = if args.last.is_a?(Hash)
        options = args.pop
        options[:timeout]
      end

      args.flatten!(1)

      ensure_same_node(cmd, args) do |node|
        if timeout
          node.__send__(cmd, args, timeout: timeout)
        else
          node.__send__(cmd, args)
        end
      end
    end

    # Remove and get the first element in a list, or block until one is
    # available.
    def blpop(*args)
      _bpop(:blpop, args)
    end

    def bzpopmax(*args)
      _bpop(:bzpopmax, args) do |reply|
        reply.is_a?(Array) ? [reply[0], reply[1], Floatify.call(reply[2])] : reply
      end
    end

    def bzpopmin(*args)
      _bpop(:bzpopmin, args) do |reply|
        reply.is_a?(Array) ? [reply[0], reply[1], Floatify.call(reply[2])] : reply
      end
    end

    # Remove and get the last element in a list, or block until one is
    # available.
    def brpop(*args)
      _bpop(:brpop, args)
    end

    # Pop a value from a list, push it to another list and return it; or block
    # until one is available.
    def brpoplpush(source, destination, **options)
      ensure_same_node(:brpoplpush, [source, destination]) do |node|
        node.brpoplpush(source, destination, **options)
      end
    end

    # Get an element from a list by its index.
    def lindex(key, index)
      node_for(key).lindex(key, index)
    end

    # Return the index of matching elements inside a list.
    #
    # Without options, the first match from the head is returned as an Integer,
    # or nil when the element is not present. With +count:+, an Array of indexes
    # is returned (empty when nothing matches); +count: 0+ returns every match.
    # A negative +rank:+ searches from the tail, and +maxlen:+ limits how many
    # elements are compared.
    #
    # @example First occurrence
    #   redis.lpos("list", "a")
    #     # => 0
    # @example Second occurrence, then every occurrence
    #   redis.lpos("list", "a", rank: 2)
    #     # => 2
    #   redis.lpos("list", "a", count: 0)
    #     # => [0, 2, 4]
    #
    # @param [String] key
    # @param [String] element value to search for
    # @option options [Integer] :rank which match to return; negative values search from the tail
    # @option options [Integer] :count number of matches to return; `0` returns all of them
    # @option options [Integer] :maxlen maximum number of elements to compare
    # @return [Integer, Array<Integer>, nil]
    def lpos(key, element, **options)
      node_for(key).lpos(key, element, **options)
    end

    # Insert an element before or after another element in a list.
    def linsert(key, where, pivot, value)
      node_for(key).linsert(key, where, pivot, value)
    end

    # Get a range of elements from a list.
    def lrange(key, start, stop)
      node_for(key).lrange(key, start, stop)
    end

    # Remove elements from a list.
    def lrem(key, count, value)
      node_for(key).lrem(key, count, value)
    end

    # Set the value of an element in a list by its index.
    def lset(key, index, value)
      node_for(key).lset(key, index, value)
    end

    # Trim a list to the specified range.
    def ltrim(key, start, stop)
      node_for(key).ltrim(key, start, stop)
    end

    # Iterate over keys, blocking and removing elements from the first non empty liist found.
    def blmpop(timeout, *keys, modifier: "LEFT", count: nil)
      ensure_same_node(:blmpop, keys) do |node|
        node.blmpop(timeout, *keys, modifier: modifier, count: count)
      end
    end

    # Iterate over keys, removing elements from the first non list found.
    def lmpop(*keys, modifier: "LEFT", count: nil)
      ensure_same_node(:lmpop, keys) do |node|
        node.lmpop(*keys, modifier: modifier, count: count)
      end
    end

    # Get the number of members in a set.
    def scard(key)
      node_for(key).scard(key)
    end

    # Add one or more members to a set.
    def sadd(key, *members)
      node_for(key).sadd(key, *members)
    end

    # Add one or more members to a set.
    def sadd?(key, *members)
      node_for(key).sadd?(key, *members)
    end

    # Add one or more members to a set and optionally set their expiration.
    def saddex(key, *members, mnx: nil, mxx: nil, ex: nil, px: nil, exat: nil, pxat: nil, keepttl: false)
      node_for(key).saddex(key, *members, mnx: mnx, mxx: mxx, ex: ex, px: px, exat: exat, pxat: pxat, keepttl: keepttl)
    end

    # Remove one or more members from a set.
    def srem(key, *members)
      node_for(key).srem(key, *members)
    end

    # Remove one or more members from a set.
    def srem?(key, *members)
      node_for(key).srem?(key, *members)
    end

    # Remove and return a random member from a set.
    def spop(key, count = nil)
      node_for(key).spop(key, count)
    end

    # Get a random member from a set.
    def srandmember(key, count = nil)
      node_for(key).srandmember(key, count)
    end

    # Move a member from one set to another.
    def smove(source, destination, member)
      ensure_same_node(:smove, [source, destination]) do |node|
        node.smove(source, destination, member)
      end
    end

    # Determine if a given value is a member of a set.
    def sismember(key, member)
      node_for(key).sismember(key, member)
    end

    # Determine if multiple values are members of a set.
    def smismember(key, *members)
      node_for(key).smismember(key, *members)
    end

    # Set the time to live in seconds for one or more set members.
    def sexpire(key, ttl, *members, nx: nil, xx: nil, gt: nil, lt: nil)
      node_for(key).sexpire(key, ttl, *members, nx: nx, xx: xx, gt: gt, lt: lt)
    end

    # Set the time to live in milliseconds for one or more set members.
    def spexpire(key, ttl, *members, nx: nil, xx: nil, gt: nil, lt: nil)
      node_for(key).spexpire(key, ttl, *members, nx: nx, xx: xx, gt: gt, lt: lt)
    end

    # Set the expiration for one or more set members as an absolute Unix
    # timestamp in seconds.
    def sexpireat(key, unix_time_seconds, *members, nx: nil, xx: nil, gt: nil, lt: nil)
      node_for(key).sexpireat(key, unix_time_seconds, *members, nx: nx, xx: xx, gt: gt, lt: lt)
    end

    # Set the expiration for one or more set members as an absolute Unix
    # timestamp in milliseconds.
    def spexpireat(key, unix_time_milliseconds, *members, nx: nil, xx: nil, gt: nil, lt: nil)
      node_for(key).spexpireat(key, unix_time_milliseconds, *members, nx: nx, xx: xx, gt: gt, lt: lt)
    end

    # Get the time to live in seconds for one or more set members.
    def sttl(key, *members)
      node_for(key).sttl(key, *members)
    end

    # Get the time to live in milliseconds for one or more set members.
    def spttl(key, *members)
      node_for(key).spttl(key, *members)
    end

    # Get the expiration of one or more set members as an absolute Unix
    # timestamp in seconds.
    def sexpiretime(key, *members)
      node_for(key).sexpiretime(key, *members)
    end

    # Get the expiration of one or more set members as an absolute Unix
    # timestamp in milliseconds.
    def spexpiretime(key, *members)
      node_for(key).spexpiretime(key, *members)
    end

    # Remove the expiration from one or more set members.
    def spersist(key, *members)
      node_for(key).spersist(key, *members)
    end

    # Get all the members in a set.
    def smembers(key)
      node_for(key).smembers(key)
    end

    # Scan a set
    def sscan(key, cursor, **options)
      node_for(key).sscan(key, cursor, **options)
    end

    # Scan a set and return an enumerator
    def sscan_each(key, **options, &block)
      node_for(key).sscan_each(key, **options, &block)
    end

    # Subtract multiple sets.
    def sdiff(*keys)
      keys.flatten!(1)
      ensure_same_node(:sdiff, keys) do |node|
        node.sdiff(keys)
      end
    end

    # Subtract multiple sets and store the resulting set in a key.
    def sdiffstore(destination, *keys)
      keys.flatten!(1)
      ensure_same_node(:sdiffstore, [destination].concat(keys)) do |node|
        node.sdiffstore(destination, keys)
      end
    end

    # Get the number of members in the difference between the first set and
    # all successive sets.
    def sdiffcard(*keys, limit: nil)
      keys.flatten!(1)
      ensure_same_node(:sdiffcard, keys) do |node|
        node.sdiffcard(keys, limit: limit)
      end
    end

    # Intersect multiple sets.
    def sinter(*keys)
      keys.flatten!(1)
      ensure_same_node(:sinter, keys) do |node|
        node.sinter(keys)
      end
    end

    # Get the number of members in the intersection of multiple sets.
    def sintercard(*keys, limit: nil)
      keys.flatten!(1)
      ensure_same_node(:sintercard, keys) do |node|
        node.sintercard(keys, limit: limit)
      end
    end

    # Intersect multiple sets and store the resulting set in a key.
    def sinterstore(destination, *keys)
      keys.flatten!(1)
      ensure_same_node(:sinterstore, [destination].concat(keys)) do |node|
        node.sinterstore(destination, keys)
      end
    end

    # Add multiple sets.
    def sunion(*keys)
      keys.flatten!(1)
      ensure_same_node(:sunion, keys) do |node|
        node.sunion(keys)
      end
    end

    # Add multiple sets and store the resulting set in a key.
    def sunionstore(destination, *keys)
      keys.flatten!(1)
      ensure_same_node(:sunionstore, [destination].concat(keys)) do |node|
        node.sunionstore(destination, keys)
      end
    end

    # Get the number of distinct members in the union of multiple sets.
    def sunioncard(*keys, approx: false, limit: nil)
      keys.flatten!(1)
      ensure_same_node(:sunioncard, keys) do |node|
        node.sunioncard(keys, approx: approx, limit: limit)
      end
    end

    # Get the number of members in a sorted set.
    def zcard(key)
      node_for(key).zcard(key)
    end

    # Add one or more members to a sorted set, or update the score for members
    # that already exist.
    def zadd(key, *args)
      node_for(key).zadd(key, *args)
    end
    ruby2_keywords(:zadd) if respond_to?(:ruby2_keywords, true)

    # Increment the score of a member in a sorted set.
    def zincrby(key, increment, member)
      node_for(key).zincrby(key, increment, member)
    end

    # Remove one or more members from a sorted set.
    def zrem(key, member)
      node_for(key).zrem(key, member)
    end

    # Get the score associated with the given member in a sorted set.
    def zscore(key, member)
      node_for(key).zscore(key, member)
    end

    # Get one or more random members from a sorted set.
    def zrandmember(key, count = nil, **options)
      node_for(key).zrandmember(key, count, **options)
    end

    # Get the scores associated with the given members in a sorted set.
    def zmscore(key, *members)
      node_for(key).zmscore(key, *members)
    end

    # Iterate over keys, blocking and removing members from the first non empty sorted set found.
    def bzmpop(timeout, *keys, modifier: "MIN", count: nil)
      ensure_same_node(:bzmpop, keys) do |node|
        node.bzmpop(timeout, *keys, modifier: modifier, count: count)
      end
    end

    # Iterate over keys, removing members from the first non empty sorted set found.
    def zmpop(*keys, modifier: "MIN", count: nil)
      ensure_same_node(:zmpop, keys) do |node|
        node.zmpop(*keys, modifier: modifier, count: count)
      end
    end

    # Atomically move members from one sorted set to another, preserving their scores.
    def zmove(source, destination, **options)
      ensure_same_node(:zmove, [source, destination]) do |node|
        node.zmove(source, destination, **options)
      end
    end

    # Atomically move the lowest- or highest-scoring members from one sorted set to
    # another, or block until a member is available or the timeout expires.
    def bzmove(source, destination, **options)
      ensure_same_node(:bzmove, [source, destination]) do |node|
        node.bzmove(source, destination, **options)
      end
    end

    # Atomically move the given members from one sorted set to another, preserving their scores.
    def zmovemember(source, destination, members, **options)
      ensure_same_node(:zmovemember, [source, destination]) do |node|
        node.zmovemember(source, destination, members, **options)
      end
    end

    # Return a range of members in a sorted set, by index, score or lexicographical ordering.
    def zrange(key, start, stop, **options)
      node_for(key).zrange(key, start, stop, **options)
    end

    # Select a range of members in a sorted set, by index, score or lexicographical ordering
    # and store the resulting sorted set in a new key.
    def zrangestore(dest_key, src_key, start, stop, **options)
      ensure_same_node(:zrangestore, [dest_key, src_key]) do |node|
        node.zrangestore(dest_key, src_key, start, stop, **options)
      end
    end

    # Return a range of members in a sorted set, by index, with scores ordered
    # from high to low.
    def zrevrange(key, start, stop, **options)
      node_for(key).zrevrange(key, start, stop, **options)
    end

    # Determine the index of a member in a sorted set.
    def zrank(key, member, **options)
      node_for(key).zrank(key, member, **options)
    end

    # Determine the index of a member in a sorted set, with scores ordered from
    # high to low.
    def zrevrank(key, member, **options)
      node_for(key).zrevrank(key, member, **options)
    end

    # Remove all members in a sorted set within the given indexes.
    def zremrangebyrank(key, start, stop)
      node_for(key).zremrangebyrank(key, start, stop)
    end

    # Return a range of members in a sorted set, by score.
    def zrangebyscore(key, min, max, **options)
      node_for(key).zrangebyscore(key, min, max, **options)
    end

    # Return a range of members in a sorted set, by score, with scores ordered
    # from high to low.
    def zrevrangebyscore(key, max, min, **options)
      node_for(key).zrevrangebyscore(key, max, min, **options)
    end

    # Remove all members in a sorted set within the given scores.
    def zremrangebyscore(key, min, max)
      node_for(key).zremrangebyscore(key, min, max)
    end

    # Get the number of members in a particular score range.
    def zcount(key, min, max)
      node_for(key).zcount(key, min, max)
    end

    # Get the intersection of multiple sorted sets
    def zinter(*keys, **options)
      keys.flatten!(1)
      ensure_same_node(:zinter, keys) do |node|
        node.zinter(keys, **options)
      end
    end

    # Get the number of members in the intersection of multiple sorted sets.
    def zintercard(*keys, limit: nil)
      keys.flatten!(1)
      ensure_same_node(:zintercard, keys) do |node|
        node.zintercard(keys, limit: limit)
      end
    end

    # Intersect multiple sorted sets and store the resulting sorted set in a new
    # key.
    def zinterstore(destination, *keys, **options)
      keys.flatten!(1)
      ensure_same_node(:zinterstore, [destination].concat(keys)) do |node|
        node.zinterstore(destination, keys, **options)
      end
    end

    # Return the union of multiple sorted sets.
    def zunion(*keys, **options)
      keys.flatten!(1)
      ensure_same_node(:zunion, keys) do |node|
        node.zunion(keys, **options)
      end
    end

    # Add multiple sorted sets and store the resulting sorted set in a new key.
    def zunionstore(destination, *keys, **options)
      keys.flatten!(1)
      ensure_same_node(:zunionstore, [destination].concat(keys)) do |node|
        node.zunionstore(destination, keys, **options)
      end
    end

    # Return the difference between the first and all successive input sorted sets.
    def zdiff(*keys, **options)
      keys.flatten!(1)
      ensure_same_node(:zdiff, keys) do |node|
        node.zdiff(keys, **options)
      end
    end

    # Compute the difference between the first and all successive input sorted sets
    # and store the resulting sorted set in a new key.
    def zdiffstore(destination, *keys, **options)
      keys.flatten!(1)
      ensure_same_node(:zdiffstore, [destination] + keys) do |node|
        node.zdiffstore(destination, keys, **options)
      end
    end

    # Get the number of fields in a hash.
    def hlen(key)
      node_for(key).hlen(key)
    end

    # Set multiple hash fields to multiple values.
    def hset(key, *attrs)
      node_for(key).hset(key, *attrs)
    end

    # Set the value of a hash field, only if the field does not exist.
    def hsetnx(key, field, value)
      node_for(key).hsetnx(key, field, value)
    end

    # Set multiple hash fields to multiple values.
    def hmset(key, *attrs)
      node_for(key).hmset(key, *attrs)
    end

    def mapped_hmset(key, hash)
      node_for(key).hmset(key, hash)
    end

    # Get the value of a hash field.
    def hget(key, field)
      node_for(key).hget(key, field)
    end

    # Get the values of all the given hash fields.
    def hmget(key, *fields)
      fields.flatten!(1)
      node_for(key).hmget(key, fields)
    end

    def mapped_hmget(key, *fields)
      fields.flatten!(1)
      node_for(key).mapped_hmget(key, fields)
    end

    def hrandfield(key, count = nil, **options)
      node_for(key).hrandfield(key, count, **options)
    end

    # Delete one or more hash fields.
    def hdel(key, *fields)
      fields.flatten!(1)
      node_for(key).hdel(key, fields)
    end

    # Get the value of one or more hash fields and delete them.
    def hgetdel(key, *fields)
      fields.flatten!(1)
      node_for(key).hgetdel(key, fields)
    end

    # Get the value of one or more hash fields and optionally set their expiration.
    def hgetex(key, *fields, ex: nil, px: nil, exat: nil, pxat: nil, persist: false)
      fields.flatten!(1)
      node_for(key).hgetex(key, *fields, ex: ex, px: px, exat: exat, pxat: pxat, persist: persist)
    end

    # Set the value of one or more hash fields, and optionally their expiration.
    def hsetex(key, *attrs, fnx: nil, fxx: nil, ex: nil, px: nil, exat: nil, pxat: nil, keepttl: false)
      node_for(key).hsetex(key, *attrs, fnx: fnx, fxx: fxx, ex: ex, px: px, exat: exat, pxat: pxat, keepttl: keepttl)
    end

    # Determine if a hash field exists.
    def hexists(key, field)
      node_for(key).hexists(key, field)
    end

    # Increment the integer value of a hash field by the given integer number.
    def hincrby(key, field, increment)
      node_for(key).hincrby(key, field, increment)
    end

    # Increment the numeric value of a hash field by the given float number.
    def hincrbyfloat(key, field, increment)
      node_for(key).hincrbyfloat(key, field, increment)
    end

    # Get all the fields in a hash.
    def hkeys(key)
      node_for(key).hkeys(key)
    end

    # Get all the values in a hash.
    def hvals(key)
      node_for(key).hvals(key)
    end

    # Get all the fields and values in a hash.
    def hgetall(key)
      node_for(key).hgetall(key)
    end

    # Set the time to live in seconds for one or more hash fields.
    #
    # @param [String] key
    # @param [Integer] ttl
    # @param [Array<String>] fields
    # @option options [Boolean] :nx, :xx, :gt, :lt at most one expiry condition
    # @return [Array<Integer>] per-field feedback, see Redis::Commands::Hashes#hexpire
    def hexpire(key, ttl, *fields, nx: nil, xx: nil, gt: nil, lt: nil)
      node_for(key).hexpire(key, ttl, *fields, nx: nx, xx: xx, gt: gt, lt: lt)
    end

    def httl(key, *fields)
      node_for(key).httl(key, *fields)
    end

    # Scan a hash
    def hscan(key, cursor, **options)
      node_for(key).hscan(key, cursor, **options)
    end

    # Scan a hash and return an enumerator
    def hscan_each(key, **options, &block)
      node_for(key).hscan_each(key, **options, &block)
    end

    # Get the length of the value stored in a hash field
    def hstrlen(key, field)
      node_for(key).hstrlen(key, field)
    end

    def hpexpire(key, ttl, *fields, nx: nil, xx: nil, gt: nil, lt: nil)
      node_for(key).hpexpire(key, ttl, *fields, nx: nx, xx: xx, gt: gt, lt: lt)
    end

    def hpttl(key, *fields)
      node_for(key).hpttl(key, *fields)
    end

    # Set the expiration for one or more hash fields as an absolute Unix timestamp
    # in seconds.
    #
    # @param [String] key
    # @param [Integer] unix_time_seconds absolute expiration timestamp in seconds since epoch
    # @param [Array<String>] fields
    # @option options [Boolean] :nx, :xx, :gt, :lt at most one expiry condition
    # @return [Array<Integer>] per-field feedback, see Redis::Commands::Hashes#hexpireat
    def hexpireat(key, unix_time_seconds, *fields, nx: nil, xx: nil, gt: nil, lt: nil)
      node_for(key).hexpireat(key, unix_time_seconds, *fields, nx: nx, xx: xx, gt: gt, lt: lt)
    end

    # Set the expiration for one or more hash fields as an absolute Unix timestamp
    # in milliseconds.
    #
    # @param [String] key
    # @param [Integer] unix_time_milliseconds absolute expiration timestamp in milliseconds since epoch
    # @param [Array<String>] fields
    # @option options [Boolean] :nx, :xx, :gt, :lt at most one expiry condition
    # @return [Array<Integer>] per-field feedback, see Redis::Commands::Hashes#hpexpireat
    def hpexpireat(key, unix_time_milliseconds, *fields, nx: nil, xx: nil, gt: nil, lt: nil)
      node_for(key).hpexpireat(key, unix_time_milliseconds, *fields, nx: nx, xx: xx, gt: gt, lt: lt)
    end

    # Get the expiration of one or more hash fields as an absolute Unix timestamp
    # in seconds.
    #
    # @param [String] key
    # @param [Array<String>] fields
    # @return [Array<Integer>] per-field timestamps in seconds, see Redis::Commands::Hashes#hexpiretime
    def hexpiretime(key, *fields)
      node_for(key).hexpiretime(key, *fields)
    end

    # Get the expiration of one or more hash fields as an absolute Unix timestamp
    # in milliseconds.
    #
    # @param [String] key
    # @param [Array<String>] fields
    # @return [Array<Integer>] per-field timestamps in milliseconds, see Redis::Commands::Hashes#hpexpiretime
    def hpexpiretime(key, *fields)
      node_for(key).hpexpiretime(key, *fields)
    end

    # Remove the expiration from one or more hash fields, making them persistent.
    #
    # @param [String] key
    # @param [Array<String>] fields
    # @return [Array<Integer>] per-field feedback, see Redis::Commands::Hashes#hpersist
    def hpersist(key, *fields)
      node_for(key).hpersist(key, *fields)
    end

    # Register a fieldset on every ring node. Fieldsets are scoped to a physical
    # connection, so every node that may receive an `himport_set` for a key it
    # owns needs the fieldset on its own connection.
    def himport_prepare(fieldset_name, *fields)
      fields.flatten!(1)
      fields.map! { |field| field.dup.freeze }
      results = on_each_node(:himport_prepare, fieldset_name, fields)
      @himport_fieldsets[fieldset_name.to_s] = fields.freeze
      results
    end

    # Create or fully replace a hash from a fieldset prepared on the key's node.
    def himport_set(key, fieldset_name, *values)
      values.flatten!(1)
      node_for(key).himport_set(key, fieldset_name, values)
    end

    # Remove a fieldset from every ring node.
    def himport_discard(fieldset_name)
      results = on_each_node(:himport_discard, fieldset_name)
      @himport_fieldsets.delete(fieldset_name.to_s)
      results
    end

    # Remove all fieldsets from every ring node.
    def himport_discard_all
      results = on_each_node(:himport_discard_all)
      @himport_fieldsets.clear
      results
    end

    # Add one or more geospatial items to a sorted set.
    def geoadd(key, *member, **options)
      node_for(key).geoadd(key, *member, **options)
    end

    # Get geohash strings representing the position of one or more members.
    def geohash(key, member)
      node_for(key).geohash(key, member)
    end

    # Get longitude and latitude of one or more members of a geospatial index.
    def geopos(key, member)
      node_for(key).geopos(key, member)
    end

    # Get the distance between two members of a geospatial index.
    def geodist(key, member1, member2, unit = 'm')
      node_for(key).geodist(key, member1, member2, unit)
    end

    # Query a geospatial index for members within a given radius from a point.
    def georadius(*args, **geoptions)
      key = args.first
      node_for(key).georadius(*args, **geoptions)
    end

    # Query a geospatial index for members within a given radius from an existing member.
    def georadiusbymember(*args, **geoptions)
      key = args.first
      node_for(key).georadiusbymember(*args, **geoptions)
    end

    # Search a geospatial index for members within a given shape from a center point.
    def geosearch(key, **options)
      node_for(key).geosearch(key, **options)
    end

    # Like #geosearch, but stores the result in a destination key.
    # Destination and source must hash to the same node; use a key tag to ensure that.
    def geosearchstore(destination, source, **options)
      ensure_same_node(:geosearchstore, [destination, source]) do |node|
        node.geosearchstore(destination, source, **options)
      end
    end

    # Post a message to a channel.
    def publish(channel, message)
      node_for(channel).publish(channel, message)
    end

    def subscribed?
      !!@subscribed_node
    end

    # Listen for messages published to the given channels.
    def subscribe(channel, *channels, &block)
      if channels.empty?
        @subscribed_node = node_for(channel)
        @subscribed_node.subscribe(channel, &block)
      else
        ensure_same_node(:subscribe, [channel] + channels) do |node|
          @subscribed_node = node
          node.subscribe(channel, *channels, &block)
        end
      end
    end

    # Stop listening for messages posted to the given channels.
    def unsubscribe(*channels)
      raise SubscriptionError, "Can't unsubscribe if not subscribed." unless subscribed?

      @subscribed_node.unsubscribe(*channels)
    end

    # Listen for messages published to channels matching the given patterns.
    # See the [Redis Server PSUBSCRIBE documentation](https://redis.io/docs/latest/commands/psubscribe/)
    # for further details
    def psubscribe(*channels, &block)
      raise NotImplementedError
    end

    # Stop listening for messages posted to channels matching the given
    # patterns.
    # See the [Redis Server PUNSUBSCRIBE documentation](https://redis.io/docs/latest/commands/punsubscribe/)
    # for further details
    def punsubscribe(*channels)
      raise NotImplementedError
    end

    # Watch the given keys to determine execution of the MULTI/EXEC block.
    def watch(*keys, &block)
      ensure_same_node(:watch, keys) do |node|
        watch_key = @watch_key = key_tag(keys.first) || keys.first.to_s
        @released_watch_key = nil

        begin
          node.watch(*keys, &block)
        rescue StandardError => error
          # The block can end the first watch with #multi and then watch a key on another node.
          # Redis#watch skips UNWATCH on a connection error, which may come from another client.
          current = @watch_key
          @watch_key = @released_watch_key = nil
          unwatch_after_error(current) if current && (current != watch_key || error.is_a?(ConnectionError))
          raise
        end
      end
    end

    # Forget about all watched keys.
    def unwatch
      key = transaction_key
      raise CannotDistribute, :unwatch unless key

      result = node_for(key).unwatch
      @watch_key = @released_watch_key = nil
      result
    end

    def pipelined
      raise CannotDistribute, :pipelined
    end

    # Mark the start of a transaction block.
    def multi(&block)
      key = transaction_key
      raise CannotDistribute, :multi unless key

      node = node_for(key)
      begin
        result = node.multi(&block)
      rescue StandardError
        # If the block raised, no MULTI/EXEC was sent and the server still watches the keys. The
        # error may come from another connection, so the UNWATCH is always attempted.
        begin
          unwatch_after_error(key)
        ensure
          release_watch_key(key)
        end
        raise
      end

      begin
        # A block that queues no command sends no MULTI/EXEC, so the server still watches the keys.
        node.unwatch if result == []
      ensure
        release_watch_key(key)
      end
      result
    end

    # Execute all commands issued after MULTI.
    def exec
      key = transaction_key
      raise CannotDistribute, :exec unless key

      result = node_for(key).exec
      @watch_key = @released_watch_key = nil
      result
    end

    # Discard all commands issued after MULTI.
    def discard
      key = transaction_key
      raise CannotDistribute, :discard unless key

      result = node_for(key).discard
      @watch_key = @released_watch_key = nil
      result
    end

    # Control remote script registry.
    def script(subcommand, *args)
      on_each_node(:script, subcommand, *args)
    end

    # Manage Redis Functions libraries.
    #
    # Function libraries are server-global rather than per-database, so the fan-out runs
    # once per physical server: ring nodes differing only by database would re-run
    # mutations (e.g. FUNCTION LOAD) against the same server and fail on collision.
    def function(subcommand, *args, **options)
      # Both RedisClient::Config and RedisClient::SentinelConfig expose the address;
      # for a sentinel-backed node it is the currently resolved master.
      function_nodes = nodes.uniq do |node|
        config = node._client.config
        [config.path, config.host, config.port]
      end

      if subcommand.to_s.downcase == "kill"
        # Only the node actually running a function replies OK; idle nodes raise NOTBUSY.
        # Succeed when any node killed a function, mirroring the cluster client's
        # one_succeeded fan-out semantics.
        not_busy = nil
        killed = function_nodes.filter_map do |node|
          node.function(:kill)
        rescue CommandError => e
          raise unless e.message.start_with?("NOTBUSY")

          not_busy = e
          nil
        end

        raise not_busy if killed.empty? && not_busy

        killed.first
      else
        function_nodes.map { |node| node.function(subcommand, *args, **options) }
      end
    end

    # Add a new element into a vector set, or update its vector if it already exists.
    def vadd(key, vector, element, **options)
      node_for(key).vadd(key, vector, element, **options)
    end

    # Return the number of elements in a vector set.
    def vcard(key)
      node_for(key).vcard(key)
    end

    # Return the number of dimensions of the vectors in a vector set.
    def vdim(key)
      node_for(key).vdim(key)
    end

    # Return the approximate vector associated with an element in a vector set.
    def vemb(key, element, **options)
      node_for(key).vemb(key, element, **options)
    end

    # Associate, update or delete the JSON attributes of an element in a vector set.
    def vsetattr(key, element, attributes)
      node_for(key).vsetattr(key, element, attributes)
    end

    # Return the JSON attributes associated with an element in a vector set.
    def vgetattr(key, element, **options)
      node_for(key).vgetattr(key, element, **options)
    end

    # Return elements of a vector set by vector similarity.
    def vsim(key, **options)
      node_for(key).vsim(key, **options)
    end

    # Remove an element from a vector set.
    def vrem(key, element)
      node_for(key).vrem(key, element)
    end

    # Check if an element exists in a vector set.
    def vismember(key, element)
      node_for(key).vismember(key, element)
    end

    # Return the neighbors of an element at each layer in the HNSW graph.
    def vlinks(key, element, **options)
      node_for(key).vlinks(key, element, **options)
    end

    # Return metadata and internal details about a vector set.
    def vinfo(key)
      node_for(key).vinfo(key)
    end

    # Return one or more random elements from a vector set.
    def vrandmember(key, count = nil)
      node_for(key).vrandmember(key, count)
    end

    # Return elements of a vector set in a lexicographical range.
    def vrange(key, start, stop, count = nil)
      node_for(key).vrange(key, start, stop, count)
    end

    # Set one or more contiguous values starting at an index in an array.
    def arset(key, index, *values)
      node_for(key).arset(key, index, *values)
    end

    # Get the value at an index in an array.
    def arget(key, index)
      node_for(key).arget(key, index)
    end

    # Set multiple index-value pairs in an array.
    def armset(key, *pairs)
      node_for(key).armset(key, *pairs)
    end

    # Get values at multiple indices in an array.
    def armget(key, *indices)
      node_for(key).armget(key, *indices)
    end

    # Get values in a range of indices.
    def argetrange(key, start, stop)
      node_for(key).argetrange(key, start, stop)
    end

    # Get the length of an array (max index + 1).
    def arlen(key)
      node_for(key).arlen(key)
    end

    # Get the number of non-empty elements in an array.
    def arcount(key)
      node_for(key).arcount(key)
    end

    # Delete elements at the specified indices in an array.
    def ardel(key, *indices)
      node_for(key).ardel(key, *indices)
    end

    # Delete elements in one or more inclusive index ranges.
    def ardelrange(key, *ranges)
      node_for(key).ardelrange(key, *ranges)
    end

    # Insert one or more values at the array's insert cursor.
    def arinsert(key, *values)
      node_for(key).arinsert(key, *values)
    end

    # Set the insert cursor of an array to a specific index.
    def arseek(key, index)
      node_for(key).arseek(key, index)
    end

    # Get the next index ARINSERT would use.
    def arnext(key)
      node_for(key).arnext(key)
    end

    # Get the most recently inserted elements.
    def arlastitems(key, count, rev: false)
      node_for(key).arlastitems(key, count, rev: rev)
    end

    # Insert one or more values into an array used as a fixed-size ring buffer.
    def arring(key, size, *values)
      node_for(key).arring(key, size, *values)
    end

    # Iterate existing elements in an index range.
    def arscan(key, start, stop, limit: nil)
      node_for(key).arscan(key, start, stop, limit: limit)
    end

    # Search array elements within an index range using textual predicates.
    def argrep(key, start, stop, **options)
      node_for(key).argrep(key, start, stop, **options)
    end

    # Perform an aggregate operation on the elements in a range.
    def arop(key, start, stop, operation, value: nil)
      node_for(key).arop(key, start, stop, operation, value: value)
    end

    # Get metadata about an array.
    def arinfo(key, full: false)
      node_for(key).arinfo(key, full: full)
    end

    # Return the active protection flags of a key.
    def bless_get(key)
      node_for(key).bless_get(key)
    end

    # Add a protection flag to a key.
    def bless_set(key, flag)
      node_for(key).bless_set(key, flag)
    end

    # Remove a protection flag from a key.
    def bless_clear(key, flag)
      node_for(key).bless_clear(key, flag)
    end

    # A BLESS SCAN cursor is only meaningful on the node that issued it, so a
    # single cursor cannot drive an iteration across independent ring nodes.
    # Use #bless_scan_each, which iterates every node in turn.
    def bless_scan(_cursor, _flag, **_options)
      raise NotImplementedError
    end

    # Iterate every key that carries the given protection flag, node by node
    # in ring order.
    def bless_scan_each(flag, **options, &block)
      return to_enum(:bless_scan_each, flag, **options) unless block_given?

      nodes.each { |node| node.bless_scan_each(flag, **options, &block) }
    end

    # Add one or more members to a HyperLogLog structure.
    def pfadd(key, member)
      node_for(key).pfadd(key, member)
    end

    # Get the approximate cardinality of members added to HyperLogLog structure.
    def pfcount(*keys)
      ensure_same_node(:pfcount, keys.flatten(1)) do |node|
        node.pfcount(keys)
      end
    end

    # Merge multiple HyperLogLog values into an unique value that will approximate the cardinality of the union of
    # the observed Sets of the source HyperLogLog structures.
    def pfmerge(dest_key, *source_key)
      ensure_same_node(:pfmerge, [dest_key, *source_key]) do |node|
        node.pfmerge(dest_key, *source_key)
      end
    end

    def _eval(cmd, args)
      script = args.shift
      options = args.pop if args.last.is_a?(Hash)
      options ||= {}

      keys = args.shift || options[:keys] || []
      argv = args.shift || options[:argv] || []

      ensure_same_node(cmd, keys) do |node|
        node.send(cmd, script, keys, argv)
      end
    end

    # Evaluate Lua script.
    def eval(*args)
      _eval(:eval, args)
    end

    # Evaluate Lua script by its SHA.
    def evalsha(*args)
      _eval(:evalsha, args)
    end

    # Invoke a Redis Function.
    def fcall(*args)
      _eval(:fcall, args)
    end

    # Invoke a read-only Redis Function.
    def fcall_ro(*args)
      _eval(:fcall_ro, args)
    end

    def inspect
      "#<Redis client v#{Redis::VERSION} for #{nodes.map(&:id).join(', ')}>"
    end

    def dup
      self.class.new(@node_configs, @default_options)
    end

    protected

    def on_each_node(command, *args)
      nodes.map do |node|
        node.send(command, *args)
      end
    end

    def node_index_for(key)
      nodes.index(node_for(key))
    end

    def key_tag(key)
      key = key.to_s
      key[@tag, 1] if key.match?(@tag)
    end

    # The key #multi, #exec, #discard and #unwatch run against. After #multi the watched key no
    # longer pins other commands to its node, but these methods still target that node so that
    # an explicit #unwatch or a second #multi keeps working as before.
    def transaction_key
      @watch_key || @released_watch_key
    end

    def release_watch_key(key)
      @released_watch_key = key
      @watch_key = nil
    end

    # Cleanup while another error propagates. The error may come from a different node, so the
    # UNWATCH is always attempted, and a connection error from it does not hide the original.
    def unwatch_after_error(key)
      node_for(key).unwatch
    rescue BaseConnectionError
      nil
    end

    # Keys SORT/SORT_RO touch, for same-node routing. A BY/GET pattern without `*` never reads
    # another key (`BY nosort` skips sorting, `GET #` yields the element itself), so it is
    # left out.
    def sort_keys(key, options)
      patterns = [options[:by], *Array(options[:get])].compact.select { |pattern| pattern.to_s.include?("*") }
      [key, options[:store], *patterns].compact
    end

    def ensure_same_node(command, keys)
      all = true

      tags = keys.map do |key|
        tag = key_tag(key)
        all = false unless tag
        tag
      end

      if (all && tags.uniq.size != 1) || (!all && keys.uniq.size != 1)
        # Not 1 unique tag or not 1 unique key
        raise CannotDistribute, command
      end

      yield(node_for(keys.first))
    end
  end
end
